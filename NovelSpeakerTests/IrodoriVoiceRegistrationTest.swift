import XCTest
import SwiftUI
import Network
import Darwin
import RealmSwift
import IceCream
import CloudKit
import AVFoundation
import DataCompression
import CryptoKit
import MediaPlayer
import UIKit
import Eureka
@testable import NovelSpeaker

#if targetEnvironment(simulator)
final class IrodoriVoiceRegistrationTest: XCTestCase {
    func testPalettePlacementMigratesOnlyMissingPaletteAtFirstOff() throws {
        let old = Array(SpeechViewButtonSetting.defaultSetting.filter { $0.type != .audioCacheColors }.reversed())
        let data = try XCTUnwrap(SpeechViewButtonSetting.SettingArrayToData(settingArray: old))
        for decoded in [SpeechViewButtonSetting.DataToSettingArray(data: data), SpeechViewButtonSetting.BottomDataToSettingArray(data: data)] {
            XCTAssertEqual(decoded.first?.type, .audioCacheColors); XCTAssertEqual(decoded.first?.isOn, false)
            XCTAssertEqual(decoded.dropFirst().map { $0.type }, old.map { $0.type })
            XCTAssertEqual(decoded.dropFirst().map { $0.isOn }, old.map { $0.isOn })
            XCTAssertEqual(decoded.filter { $0.type == .audioCacheColors }.count, 1)
        }
        var moved = old; moved.insert(SpeechViewButtonSetting(type: .audioCacheColors, isOn: true), at: 3)
        let saved = try XCTUnwrap(SpeechViewButtonSetting.SettingArrayToData(settingArray: moved))
        for decoded in [SpeechViewButtonSetting.DataToSettingArray(data: saved), SpeechViewButtonSetting.BottomDataToSettingArray(data: saved)] {
            XCTAssertEqual(decoded.map { $0.type }, moved.map { $0.type }); XCTAssertEqual(decoded.map { $0.isOn }, moved.map { $0.isOn })
        }
        XCTAssertEqual(SpeechViewButtonSetting.defaultSetting.first?.type, .audioCacheColors)
        XCTAssertEqual(SpeechViewButtonSetting.defaultSetting.first?.isOn, false)
        XCTAssertEqual(SpeechViewButtonSetting.bottomDefaultSetting.first?.type, .audioCacheColors)
        XCTAssertTrue(SpeechViewButtonSetting.bottomDefaultSetting.allSatisfy { !$0.isOn })
    }
    @MainActor func testPaletteSettingsFormsSaveAndRestoreIndependentLists() throws {
        let configuration = Realm.Configuration(inMemoryIdentifier: UUID().uuidString, schemaVersion: RealmUtil.currentSchemaVersion)
        try RealmUtil.withTemporaryRealmForTesting(configuration: configuration) {
            let db = try Realm(configuration: configuration)
            let global = RealmGlobalState(); try db.write { db.add(global, update: .modified) }
            let top = SpeechViewButtonSettingsViewController(), bottom = SpeechViewBottomButtonSettingsViewController()
            top.CreateRows(settingArray: global.GetSpeechViewButtonSetting())
            bottom.CreateRows(settingArray: global.GetSpeechViewBottomButtonSetting(), isOverlapsChapterBar: false)
            let upper = try XCTUnwrap(top.form.rowBy(tag: "audioCacheColors") as? SwitchRow)
            let lower = try XCTUnwrap(bottom.form.rowBy(tag: "audioCacheColors") as? SwitchRow)
            XCTAssertEqual(upper.value, false); XCTAssertEqual(lower.value, false)
            XCTAssertEqual(top.form.allRows.first?.tag, "audioCacheColors")
            XCTAssertEqual(bottom.form.allRows.filter { SpeechViewButtonTypes(rawValue: $0.tag ?? "") != nil }.first?.tag, "audioCacheColors")
            upper.value = true; top.saveCurrentSetting()
            XCTAssertEqual(global.GetSpeechViewButtonSetting().first?.isOn, true)
            XCTAssertEqual(global.GetSpeechViewBottomButtonSetting().first?.isOn, false)
            lower.value = true; bottom.saveCurrentSetting()
            let reopened = SpeechViewBottomButtonSettingsViewController()
            reopened.CreateRows(settingArray: global.GetSpeechViewBottomButtonSetting(), isOverlapsChapterBar: false)
            XCTAssertEqual((reopened.form.rowBy(tag: "audioCacheColors") as? SwitchRow)?.value, true)
            XCTAssertEqual(upper.title, NSLocalizedString("ReaderAudioColors_Setting", comment: ""))
            var moved = global.GetSpeechViewButtonSetting()
            let palette = moved.remove(at: 0); moved.insert(palette, at: 3)
            let reordered = SpeechViewButtonSettingsViewController(); reordered.CreateRows(settingArray: moved); reordered.saveCurrentSetting()
            XCTAssertEqual(global.GetSpeechViewButtonSetting().map { $0.type }, moved.map { $0.type })
            let restored = SpeechViewButtonSettingsViewController(); restored.CreateRows(settingArray: global.GetSpeechViewButtonSetting())
            XCTAssertEqual(restored.form.allRows[3].tag, "audioCacheColors")
        }
    }
    @MainActor func testPaletteConfiguredFactoriesRespectOrderAndExcludeWeb() {
        let normal = SpeechViewController(), web = WebSpeechViewController()
        XCTAssertFalse(normal.audioColorsEnabled); normal.audioColorsEnabled = true
        let settings = [SpeechViewButtonSetting(type: .audioCacheColors, isOn: true), SpeechViewButtonSetting(type: .manualDialogue, isOn: true), SpeechViewButtonSetting(type: .speechStop, isOn: true)]
        for bottom in [false, true] {
            let buttons = normal.createSpeechViewButtonArray(novelID: "fixture", novelType: .UserCreated, aliveButtonSettings: settings, buttonSize: 28, isForBottomBar: bottom)
            XCTAssertEqual(buttons.count, 3)
            XCTAssertTrue(buttons.first?.accessibilityTraits.contains(.selected) == true)
            XCTAssertEqual(buttons.first?.accessibilityIdentifier, bottom ? "ReaderAudioColorsBottomToggle" : "ReaderAudioColorsToggle")
            let reversed = normal.createSpeechViewButtonArray(novelID: "fixture", novelType: .UserCreated, aliveButtonSettings: Array(settings.reversed()), buttonSize: 28, isForBottomBar: bottom)
            XCTAssertEqual(reversed.last?.accessibilityIdentifier, bottom ? "ReaderAudioColorsBottomToggle" : "ReaderAudioColorsToggle")
            XCTAssertTrue(web.createSpeechViewButtonArray(novelID: "fixture", novelType: .UserCreated, aliveButtonSettings: [settings[0]], buttonSize: 28, isForBottomBar: bottom).isEmpty)
            XCTAssertTrue(normal.createSpeechViewButtonArray(novelID: "fixture", novelType: .UserCreated, aliveButtonSettings: [.init(type: .audioCacheColors, isOn: false)], buttonSize: 28, isForBottomBar: bottom).isEmpty)
        }
    }
    @MainActor func testPaletteUpperAndHiddenBottomOperateOneState() {
        let normal = SpeechViewController(), host = UIView()
        host.frame = CGRect(x: 0, y: 0, width: 320, height: 600)
        let window = UIWindow(frame: host.frame), controller = UIViewController()
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first { window.windowScene = scene }
        controller.view = host; window.rootViewController = controller; window.makeKeyAndVisible(); host.layoutIfNeeded()
        defer { window.isHidden = true }
        let text = UITextView(); text.text = "fixture"; host.addSubview(text); normal.textView = text
        let settings = [SpeechViewButtonSetting(type: .audioCacheColors, isOn: true)]
        let upper = normal.createSpeechViewButtonArray(novelID: "fixture", novelType: .UserCreated, aliveButtonSettings: settings, buttonSize: 28, isForBottomBar: false)[0]
        let root = UIView(); root.addSubview(upper); normal.navigationItem.rightBarButtonItem = UIBarButtonItem(customView: root)
        let buttons = normal.createSpeechViewButtonArray(novelID: "fixture", novelType: .UserCreated, aliveButtonSettings: settings + Array(repeating: .init(type: .search, isOn: true), count: 12), buttonSize: 28, isForBottomBar: true)
        let lower = buttons[0], bar = SpeechViewBottomButtonBar(); host.addSubview(bar); bar.frame = CGRect(x: 8, y: 500, width: 300, height: 44); host.layoutIfNeeded(); bar.setButtons(buttons); bar.layoutIfNeeded(); normal.bottomButtonBar = bar
        XCTAssertFalse(normal.audioColorsEnabled)
        XCTAssertNil(lower.superview, "Palette is intentionally inside the bottom overflow")
        func menuState(_ view: UIView) -> UIAction.State? {
            if let menu = (view as? UIButton)?.menu, let action = menu.children.compactMap({ $0 as? UIAction }).first(where: { $0.identifier.rawValue == "reader.audioColors" }) { return action.state }
            return view.subviews.compactMap { menuState($0) }.first
        }
        upper.sendActions(for: .touchUpInside)
        XCTAssertTrue(normal.audioColorsEnabled)
        XCTAssertEqual(menuState(bar), .on)
        XCTAssertEqual(lower.accessibilityValue, NSLocalizedString("ReaderAudioColors_On", comment: ""))
        lower.sendActions(for: .touchUpInside)
        XCTAssertFalse(normal.audioColorsEnabled)
        XCTAssertEqual(upper.accessibilityValue, NSLocalizedString("ReaderAudioColors_Off", comment: ""))
        XCTAssertEqual(menuState(bar), .off)
    }
    private func colorSegment(_ range: NSRange, key: String?, system: Bool = false, speaker: String = "voice-a") -> ReaderAudioColorSegment {
        .init(range: range, speech: "fixture", engine: system ? "AVSpeechSynthesizer" : "IRODORI", voice: speaker, speakerKey: speaker, key: key)
    }
    @MainActor private func waitForColorSnapshot(_ overlay: ReaderAudioColorOverlay, after count: Int = 0) async throws {
        for _ in 0..<100 {
            if overlay.snapshotCount > count { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Snapshot did not arrive")
    }
    func testReaderColorRangesUseOriginalUTF16AndFullSpeechKey() throws {
        let a = CombinedSpeechBlock(block: SpeechBlockInfo(speechText: "ruby reading", displayText: "A\u{1F600}|word(reading)", voiceIdentifier: "fixture", locale: "ja-JP", pitch: 1, rate: 0.5, volume: 1, delay: 0, isMod: true, type: "IRODORI"))
        let b = CombinedSpeechBlock(block: SpeechBlockInfo(speechText: "second", displayText: "\u{1F469}\u{200D}\u{1F4BB}B", voiceIdentifier: "fixture", locale: "ja-JP", pitch: 1, rate: 0.5, volume: 1, delay: 0, isMod: false, type: "IRODORI"))
        let text = a.displayText + b.displayText
        let values = try XCTUnwrap(ReaderAudioColorSegment.make(blocks: [a, b], text: text))
        XCTAssertEqual(values[0].speech, "ruby reading")
        XCTAssertEqual(values[1].range.location, a.displayText.utf16.count)
        for (i, block) in [a, b].enumerated() { XCTAssertEqual((text as NSString).substring(with: values[i].range), block.displayText) }
        XCTAssertNil(ReaderAudioColorSegment.make(blocks: [a, b], text: "different chapter"))
        XCTAssertEqual(ReaderAudioColorSegment.fillColor(speakerKey: values[0].speakerKey, system: false), ReaderAudioColorSegment.fillColor(speakerKey: values[0].speakerKey, system: false))
    }
    func testSE2ReaderColorsUseCPUCacheRatherThanGPUCache() throws {
        // Simulate the same prepared model and speaker with distinct CPU/GPU caches.
        let source = colorSegment(NSRange(location: 0, length: 1), key: nil)
        let signature = "test-model-and-voice"
        let gpu = try XCTUnwrap(ReaderAudioColorSegment.resolvingPreparedKeys([source], usesForegroundCPU: false,
            signatureForVoice: { _ in signature }).first)
        let cpu = try XCTUnwrap(ReaderAudioColorSegment.resolvingPreparedKeys([gpu], usesForegroundCPU: true,
            signatureForVoice: { _ in signature }).first)
        XCTAssertEqual(cpu.key, VoicevoxDiskCacheStore.cpuKey(fromGPUKey: try XCTUnwrap(gpu.key)))
        XCTAssertNil(cpu.availableFill(ready: [try XCTUnwrap(gpu.key)]))
        XCTAssertNotNil(cpu.availableFill(ready: [try XCTUnwrap(cpu.key)]))
        let gpuAgain = ReaderAudioColorSegment.resolvingPreparedKeys([cpu], usesForegroundCPU: false,
            signatureForVoice: { _ in signature }).first
        XCTAssertEqual(gpuAgain?.key, gpu.key)
    }

    @MainActor func testReaderColorsGeneratedSystemAndFallbackRestoreOnlyBackground() async throws {
        let view = UITextView(frame: CGRect(x: 0, y: 0, width: 320, height: 120))
        view.attributedText = NSAttributedString(string: "abcdefghi", attributes: [.foregroundColor: UIColor.red, .font: UIFont.systemFont(ofSize: 18), .backgroundColor: UIColor.yellow])
        view.selectedRange = NSRange(location: 4, length: 2)
        let originalOffset = view.contentOffset
        let segments = [colorSegment(NSRange(location: 0, length: 3), key: "ready"), colorSegment(NSRange(location: 3, length: 3), key: "missing"), colorSegment(NSRange(location: 6, length: 3), key: nil, system: true)]
        let overlay = ReaderAudioColorOverlay(textView: view, availability: { _, _, _ in ["ready", "suffix-only"] })
        overlay.configure(text: view.text, novelID: "displayed", chapter: 3, segments: segments)
        XCTAssertFalse(overlay.enabled); XCTAssertEqual(overlay.snapshotCount, 0)
        overlay.setEnabled(true); try await waitForColorSnapshot(overlay)
        XCTAssertNotEqual(view.textStorage.attribute(.backgroundColor, at: 0, effectiveRange: nil) as? UIColor, .yellow)
        XCTAssertEqual(view.textStorage.attribute(.backgroundColor, at: 3, effectiveRange: nil) as? UIColor, .yellow, "A cached suffix alone never makes the full Irodori block ready; fallback remains Irodori")
        XCTAssertEqual(view.textStorage.attribute(.backgroundColor, at: 6, effectiveRange: nil) as? UIColor, ReaderAudioColorSegment.fillColor(speakerKey: "voice-a", system: true))
        XCTAssertEqual(view.selectedRange, NSRange(location: 4, length: 2)); XCTAssertEqual(view.contentOffset, originalOffset)
        XCTAssertEqual(view.textStorage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor, .red)
        overlay.setEnabled(false)
        for location in [0, 3, 6] { XCTAssertEqual(view.textStorage.attribute(.backgroundColor, at: location, effectiveRange: nil) as? UIColor, .yellow) }
        XCTAssertEqual(view.text, "abcdefghi")
    }
    @MainActor func testReaderColorsUpdateForMemoryEvictionDiskDeleteAndDuplicateKey() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let disk = VoicevoxDiskCacheStore(rootDirectory: directory), memory = VoicevoxWavCache(entryCapacity: 1, totalByteLimit: 100)
        let view = UITextView(); view.text = "abcdefghi"
        let overlay = ReaderAudioColorOverlay(textView: view, availability: { keys, novel, chapter in
            memory.availableKeys(among: keys).union(disk.availableKeys(novelID: novel, chapterNumber: chapter, among: keys))
        })
        let segments = [colorSegment(NSRange(location: 0, length: 3), key: "same"), colorSegment(NSRange(location: 3, length: 3), key: "same"), colorSegment(NSRange(location: 6, length: 3), key: "disk")]
        overlay.configure(text: view.text, novelID: "displayed", chapter: 2, segments: segments); overlay.setEnabled(true)
        try await waitForColorSnapshot(overlay)
        let initial = overlay.snapshotCount
        memory.store(key: "same", data: Data([1]))
        try await waitForColorSnapshot(overlay, after: initial)
        for location in [0, 3] { XCTAssertNotNil(view.textStorage.attribute(.backgroundColor, at: location, effectiveRange: nil)) }
        let before = overlay.attributePatchCount, snapshot = overlay.snapshotCount
        overlay.refresh(); try await waitForColorSnapshot(overlay, after: snapshot)
        XCTAssertEqual(overlay.attributePatchCount, before, "Unchanged snapshot must not rewrite attributes")
        let beforeEvict = overlay.snapshotCount
        memory.store(key: "another", data: Data([2]))
        try await waitForColorSnapshot(overlay, after: beforeEvict)
        XCTAssertNil(view.textStorage.attribute(.backgroundColor, at: 0, effectiveRange: nil)); XCTAssertNil(view.textStorage.attribute(.backgroundColor, at: 3, effectiveRange: nil))
        let beforeOther = overlay.snapshotCount
        try disk.store(novelID: "playing-other-book", chapterNumber: 2, key: "disk", data: Data([1]), durationSeconds: 1)
        try await waitForColorSnapshot(overlay, after: beforeOther)
        XCTAssertNil(view.textStorage.attribute(.backgroundColor, at: 6, effectiveRange: nil))
        let beforeStore = overlay.snapshotCount
        try disk.store(novelID: "displayed", chapterNumber: 2, key: "disk", data: Data([1]), durationSeconds: 1)
        try await waitForColorSnapshot(overlay, after: beforeStore)
        XCTAssertNotNil(view.textStorage.attribute(.backgroundColor, at: 6, effectiveRange: nil))
        let beforeDelete = overlay.snapshotCount
        disk.remove(novelID: "displayed", chapterNumber: 2)
        try await waitForColorSnapshot(overlay, after: beforeDelete)
        XCTAssertNil(view.textStorage.attribute(.backgroundColor, at: 6, effectiveRange: nil))
        overlay.setEnabled(false)
    }
    @MainActor func testReaderColorLateSnapshotCannotPaintNewChapterOrOff() async throws {
        let view = UITextView(); view.text = "old"
        let overlay = ReaderAudioColorOverlay(textView: view, availability: { keys, _, _ in Thread.sleep(forTimeInterval: 0.05); return keys })
        overlay.configure(text: "old", novelID: "old", chapter: 1, segments: [colorSegment(NSRange(location: 0, length: 3), key: "old")]); overlay.setEnabled(true)
        view.text = "new"; overlay.baseAttributesDidReload()
        overlay.configure(text: "new", novelID: "new", chapter: 2, segments: [colorSegment(NSRange(location: 0, length: 3), key: "new")])
        overlay.setEnabled(false)
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(view.text, "new"); XCTAssertNil(view.textStorage.attribute(.backgroundColor, at: 0, effectiveRange: nil))
        XCTAssertEqual(overlay.segments.first?.key, "new")
    }
    @MainActor func testReaderColorsDoNoSnapshotWorkWhileHiddenOrOff() async throws {
        let view = UITextView(); view.text = "abc"
        let overlay = ReaderAudioColorOverlay(textView: view, availability: { keys, _, _ in keys })
        overlay.configure(text: "abc", novelID: "fixture", chapter: 1, segments: [colorSegment(NSRange(location: 0, length: 3), key: "full")])
        overlay.setActive(false); overlay.setEnabled(true)
        VoicevoxCacheAvailabilityChanges.changed()
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(overlay.snapshotCount, 0)
        overlay.setActive(true); try await waitForColorSnapshot(overlay)
        let count = overlay.snapshotCount
        overlay.setEnabled(false); VoicevoxCacheAvailabilityChanges.changed()
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(overlay.snapshotCount, count)
        XCTAssertNil(view.textStorage.attribute(.backgroundColor, at: 0, effectiveRange: nil))
    }
    func testReaderColorPaletteAdaptsToLightAndDarkWithoutChangingText() {
        let ready = ReaderAudioColorSegment.fillColor(speakerKey: "stable", system: false)
        let gray = ReaderAudioColorSegment.fillColor(speakerKey: "ignored", system: true)
        for style in [UIUserInterfaceStyle.light, .dark] {
            let traits = UITraitCollection(userInterfaceStyle: style)
            XCTAssertGreaterThan(ready.resolvedColor(with: traits).cgColor.alpha, 0)
            XCTAssertGreaterThan(gray.resolvedColor(with: traits).cgColor.alpha, 0)
            XCTAssertNotEqual(ready.resolvedColor(with: traits), gray.resolvedColor(with: traits))
        }
    }
    @MainActor func testQueuedEngineProxyForwardsStopsAndDropsOldGeneration() {
        final class Observer: SpeakRangeDelegate {
            var stops = 0, completions = 0
            func willSpeakRange(range: NSRange) {}
            func finishSpeak(isCancel: Bool, speechString: String) { completions += 1 }
            func interruptSpeak(reason: String) { stops += 1 }
        }
        let blocks = SpeechBlockSpeaker(), observer = Observer()
        blocks.speechBlockArray = [CombinedSpeechBlock(block: SpeechBlockInfo(speechText: "synthetic unread", displayText: "synthetic unread", voiceIdentifier: "irodori", locale: "ja-JP", pitch: 1, rate: 1, volume: 0, delay: 0, isMod: false, type: "IRODORI"))]
        blocks.currentSpeakingLocation = 7; blocks.delegate = observer
        let multi = blocks.speaker
        let engine = multi.getSpeaker(voiceIdentifier: "0", locale: "ja-JP", type: "VOICEVOX")
        blocks.m_IsSpeaking = true
        multi.Speech(text: "synthetic unread", voiceIdentifier: "0", locale: "ja-JP", type: "VOICEVOX")
        let first = engine.delegate
        XCTAssertTrue(engine is VoicevoxSpeaker)
        XCTAssertTrue(String(describing: type(of: first!)).contains("SpeechQueueDelegate"))
        first?.interruptSpeak(reason: "fixture generic stop")
        XCTAssertFalse(blocks.m_IsSpeaking); XCTAssertEqual(observer.stops, 1); XCTAssertEqual(blocks.currentLocation, 7)
        blocks.m_IsSpeaking = true
        multi.Speech(text: "synthetic next", voiceIdentifier: "0", locale: "ja-JP", type: "VOICEVOX")
        first?.interruptSpeak(reason: "stale generic")
        first?.interruptSpeakForIrodoriExhaustion(reason: "stale exhaustion", eventID: UUID())
        XCTAssertTrue(blocks.m_IsSpeaking); XCTAssertEqual(observer.stops, 1)
        engine.delegate?.interruptSpeakForIrodoriExhaustion(reason: "current exhaustion", eventID: UUID())
        XCTAssertFalse(blocks.m_IsSpeaking); XCTAssertEqual(observer.stops, 2); XCTAssertEqual(observer.completions, 0)
        XCTAssertEqual(blocks.currentBlockIndex, 0); XCTAssertEqual(blocks.currentLocation, 7)
    }
    func testOnlyCurrentBackgroundDemandUnavailabilityQualifiesForAnnouncement() {
        for error in [CancellationError() as Error, IrodoriBackgroundAudioExhausted()] {
            XCTAssertTrue(VoicevoxSpeaker.backgroundDemandIsExhausted(error: error, canGenerate: false, sessionIsCurrent: true))
            XCTAssertFalse(VoicevoxSpeaker.backgroundDemandIsExhausted(error: error, canGenerate: true, sessionIsCurrent: true))
            XCTAssertFalse(VoicevoxSpeaker.backgroundDemandIsExhausted(error: error, canGenerate: false, sessionIsCurrent: false))
        }
        XCTAssertFalse(VoicevoxSpeaker.backgroundDemandIsExhausted(error: IrodoriFailure(message: "unrelated model error"), canGenerate: false, sessionIsCurrent: true))
    }
    func testExhaustionAnnouncementDeduplicatesAndInvalidatesOldCompletions() {
        var state = IrodoriExhaustionAnnouncementState()
        let event = UUID(), token = state.accept(eventID: event)!
        XCTAssertNil(state.accept(eventID: event)); XCTAssertTrue(state.isCurrent(token))
        state.invalidate(); XCTAssertFalse(state.isCurrent(token))
        XCTAssertNil(state.accept(eventID: event))
        let next = state.accept(eventID: UUID())!; XCTAssertTrue(state.isCurrent(next))
        state.invalidate(); XCTAssertFalse(state.isCurrent(next))
        for language in ["ja", "en"] {
            let bundle = Bundle(path: Bundle.main.path(forResource: language, ofType: "lproj")!)!
            let text = bundle.localizedString(forKey: "IrodoriUI_ExhaustionAnnouncement", value: nil, table: nil)
            XCTAssertFalse(text.isEmpty); XCTAssertNotEqual(text, "IrodoriUI_ExhaustionAnnouncement")
        }
    }
    func testBackgroundGenerationProhibitionIsNotAWedgeForIrodoriOnly() {
        XCTAssertTrue(SpeechBlockSpeaker.waitsForIrodoriForeground(type: "IRODORI", canGenerate: false))
        XCTAssertFalse(SpeechBlockSpeaker.waitsForIrodoriForeground(type: "IRODORI", canGenerate: true))
        XCTAssertFalse(SpeechBlockSpeaker.waitsForIrodoriForeground(type: "VOICEVOX", canGenerate: false))
        XCTAssertFalse(SpeechBlockSpeaker.waitsForIrodoriForeground(type: "AVSpeechSynthesizer", canGenerate: false))
    }
    @MainActor func testIrodoriWedgeLimitAndDuplicateExhaustionKeepUnreadBlock() {
        final class Observer: SpeakRangeDelegate {
            var stops = 0, completed = 0
            func willSpeakRange(range: NSRange) {}
            func finishSpeak(isCancel: Bool, speechString: String) { completed += 1 }
            func interruptSpeak(reason: String) { stops += 1 }
        }
        let blocks = SpeechBlockSpeaker(), observer = Observer()
        blocks.speechBlockArray = ["unread synthetic text", "next"].map { CombinedSpeechBlock(block: SpeechBlockInfo(speechText: $0, displayText: $0, voiceIdentifier: "irodori", locale: "ja-JP", pitch: 1, rate: 1, volume: 0, delay: 0, isMod: false, type: "IRODORI")) }
        blocks.currentSpeakingLocation = 7; blocks.m_IsSpeaking = true; blocks.delegate = observer
        XCTAssertTrue(blocks.stopIrodoriAtWedgeLimit(blockIndex: 0))
        XCTAssertFalse(blocks.m_IsSpeaking); XCTAssertEqual(blocks.currentBlockIndex, 0); XCTAssertEqual(blocks.currentLocation, 7)
        XCTAssertFalse(blocks.stopIrodoriAtWedgeLimit(blockIndex: 0)); XCTAssertEqual(observer.stops, 1)
        blocks.m_IsSpeaking = true
        let event = UUID(); blocks.interruptSpeakForIrodoriExhaustion(reason: "fixture", eventID: event)
        blocks.interruptSpeakForIrodoriExhaustion(reason: "fixture duplicate", eventID: event)
        XCTAssertEqual(observer.stops, 2); XCTAssertEqual(observer.completed, 0)
        XCTAssertEqual(blocks.currentBlockIndex, 0); XCTAssertEqual(blocks.currentLocation, 7)
    }
    @MainActor func testMountedReaderBarsRetainPlaybackReferenceAcrossReuseAndManualStop() {
        final class Native: SpeechViewController {
            override func loadView() { view = UIView() }
            override func viewDidLoad() {}
            override func viewWillAppear(_ animated: Bool) {}
            override func viewDidAppear(_ animated: Bool) {}
            override func viewDidLayoutSubviews() {}
            override func viewWillDisappear(_ animated: Bool) {}
            override func viewDidDisappear(_ animated: Bool) {}
            override func forceUpdateUpperButtons() {}
            override func assignBottomButtons() {}
            override func applyTheme() {}
        }
        final class Web: WebSpeechViewController {
            override func loadView() { view = UIView() }
            override func viewDidLoad() {}
            override func viewWillAppear(_ animated: Bool) {}
            override func viewDidAppear(_ animated: Bool) {}
            override func viewDidLayoutSubviews() {}
            override func viewWillDisappear(_ animated: Bool) {}
            override func viewDidDisappear(_ animated: Bool) {}
            override func forceUpdateUpperButtons() {}
            override func assignBottomButtons() {}
            override func applyTheme() {}
        }
        final class Observer: NSObject, StorySpeakerDeletgate {
            let update: () -> Void
            init(_ update: @escaping () -> Void) { self.update = update }
            func storySpeakerStartSpeechEvent(storyID: String) { update() }
            func storySpeakerStopSpeechEvent(storyID: String) { update() }
            func storySpeakerUpdateReadingPoint(storyID: String, range: NSRange) {}
            func storySpeakerStoryChanged(story: NovelSpeaker.Story) {}
        }
        let book = StorySpeaker.shared, previousStory = StorySpeaker.shared.storyID
        book.storyID = ""
        defer { book.speaker.m_IsSpeaking = false; book.storyID = previousStory }
        func drain() { RunLoop.main.run(until: Date().addingTimeInterval(0.15)) }
        for width in [375.0, 900.0] {
            for controller in [Native() as UIViewController, Web() as UIViewController] {
                let nav = UINavigationController(rootViewController: controller)
                let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: 800))
                window.rootViewController = nav; window.makeKeyAndVisible(); nav.view.layoutIfNeeded(); drain()
                let settings = [SpeechViewButtonSetting(type: .speechStop, isOn: true)]
                    + (width < 400 ? Array(repeating: SpeechViewButtonSetting(type: .search, isOn: true), count: 12) : [])
                func build() {
                    if let c = controller as? Native { c.isUpperRightButtonsChanged = true; c.assignUpperButtons(novelID: "fixture", novelType: .UserCreated, aliveButtonSettings: settings) }
                    if let c = controller as? Web { c.isUpperRightButtonsChanged = true; c.assignUpperButtons(novelID: "fixture", novelType: .UserCreated, aliveButtonSettings: settings) }
                    drain(); nav.view.layoutIfNeeded(); drain()
                }
                func button() -> UIButton? { (controller as? Native)?.startStopButton ?? (controller as? Web)?.startStopButton }
                func sync() { (controller as? Native)?.syncReaderPlaybackControls(); (controller as? Web)?.syncReaderPlaybackControls() }
                book.speaker.m_IsSpeaking = true
                build(); build(); build()
                let mounted = button(), container = NovelSpeakerUtility.UpperButtonBarLayout.rightBarCustomView(for: controller.navigationItem)
                XCTAssertNotNil(mounted)
                func playbackMenuActions() -> [UIAction] {
                    func collect(_ view: UIView) -> [UIAction] {
                        let own = (view as? UIButton)?.menu?.children.compactMap { $0 as? UIAction }.filter { $0.identifier.rawValue == "reader.playback" } ?? []
                        return own + view.subviews.flatMap { collect($0) }
                    }
                    return container.map { collect($0) } ?? []
                }
                if width < 400 { XCTAssertEqual(playbackMenuActions().count, 1) }
                else { XCTAssertNotNil(mounted?.window) }
                build()
                XCTAssertTrue(container === NovelSpeakerUtility.UpperButtonBarLayout.rightBarCustomView(for: controller.navigationItem))
                XCTAssertTrue(mounted === button(), "Reuse must preserve the mounted button reference")
                let bottom: [UIButton]
                if let c = controller as? Native { bottom = c.createSpeechViewButtonArray(novelID: "fixture", novelType: .UserCreated, aliveButtonSettings: settings, buttonSize: 28, isForBottomBar: true) }
                else { bottom = (controller as! Web).createSpeechViewButtonArray(novelID: "fixture", novelType: .UserCreated, aliveButtonSettings: settings, buttonSize: 28, isForBottomBar: true) }
                let observer = Observer { sync() }; book.AddDelegate(delegate: observer)
                sync(); drain()
                XCTAssertEqual(mounted?.accessibilityLabel, NSLocalizedString("SpeechViewController_Stop", comment: ""))
                if let c = controller as? Native { c.startStopSpeech() }
                else { (controller as! Web).startStopButtonClicked(UIBarButtonItem()) }
                drain()
                XCTAssertFalse(book.isPlayng)
                if width < 400 { XCTAssertEqual(playbackMenuActions().first?.title, NSLocalizedString("SpeechViewController_Speak", comment: "")) }
                let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in window.layer.render(in: UIGraphicsGetCurrentContext()!) }
                let attachment = XCTAttachment(image: image); attachment.name = "mounted-reader-stop-\(type(of: controller))-\(Int(width))"; attachment.lifetime = .keepAlways; add(attachment)
                for b in [mounted, bottom.first] { XCTAssertEqual(b?.accessibilityLabel, NSLocalizedString("SpeechViewController_Speak", comment: "")) }
                book.speaker.m_IsSpeaking = true; sync(); drain()
                book.interruptSpeak(reason: "fixture automatic stop"); drain()
                XCTAssertEqual(mounted?.accessibilityLabel, NSLocalizedString("SpeechViewController_Speak", comment: ""))
                book.RemoveDelegate(delegate: observer); window.isHidden = true
            }
        }
    }
    @MainActor func testMountedReaderGenerationAndSkipStatesAcrossReuseOverflowAndReentry() {
        final class Native: SpeechViewController {
            override func loadView() { view = UIView() }
            override func viewDidLoad() {}
            override func viewWillAppear(_ animated: Bool) {}
            override func viewDidAppear(_ animated: Bool) {}
            override func viewDidLayoutSubviews() {}
            override func viewWillDisappear(_ animated: Bool) {}
            override func viewDidDisappear(_ animated: Bool) {}
            override func forceUpdateUpperButtons() {}
            override func assignBottomButtons() {}
            override func applyTheme() {}
        }
        final class Web: WebSpeechViewController {
            override func loadView() { view = UIView() }
            override func viewDidLoad() {}
            override func viewWillAppear(_ animated: Bool) {}
            override func viewDidAppear(_ animated: Bool) {}
            override func viewDidLayoutSubviews() {}
            override func viewWillDisappear(_ animated: Bool) {}
            override func viewDidDisappear(_ animated: Bool) {}
            override func forceUpdateUpperButtons() {}
            override func assignBottomButtons() {}
            override func applyTheme() {}
        }
        let book = StorySpeaker.shared, previousStory = StorySpeaker.shared.storyID
        book.storyID = ""
        defer { book.speaker.m_IsSpeaking = false; book.storyID = previousStory }
        func drain() { RunLoop.main.run(until: Date().addingTimeInterval(0.15)) }
        for width in [375.0, 900.0] {
            for controller in [Native() as UIViewController, Web() as UIViewController] {
                let nav = UINavigationController(rootViewController: controller)
                let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: 800))
                window.rootViewController = nav; window.makeKeyAndVisible(); nav.view.layoutIfNeeded(); drain()
                let storyID = RealmStoryBulk.CreateUniqueID(novelID: "fixture", chapterNumber: 1)
                (controller as? Native)?.storyID = storyID
                (controller as? Web)?.targetStoryID = storyID
                let settings = [.voicevoxCacheGeneration, .skipBackward, .skipForward, .audioCacheColors, .speechStop].map { SpeechViewButtonSetting(type: $0, isOn: true) }
                    + (width < 400 ? Array(repeating: SpeechViewButtonSetting(type: .search, isOn: true), count: 12) : [])
                func build() {
                    if let c = controller as? Native { c.isUpperRightButtonsChanged = true; c.assignUpperButtons(novelID: "fixture", novelType: .UserCreated, aliveButtonSettings: settings) }
                    if let c = controller as? Web { c.isUpperRightButtonsChanged = true; c.assignUpperButtons(novelID: "fixture", novelType: .UserCreated, aliveButtonSettings: settings) }
                    drain(); nav.view.layoutIfNeeded(); drain()
                }
                func button() -> UIButton? { (controller as? Native)?.startStopButton ?? (controller as? Web)?.startStopButton }
                func sync() { (controller as? Native)?.syncReaderPlaybackControls(); (controller as? Web)?.syncReaderPlaybackControls() }
                book.speaker.m_IsSpeaking = true
                build(); build(); build()
                let mounted = button(), container = NovelSpeakerUtility.UpperButtonBarLayout.rightBarCustomView(for: controller.navigationItem)
                XCTAssertNotNil(mounted)
                func playbackMenuActions() -> [UIAction] {
                    func collect(_ view: UIView) -> [UIAction] {
                        let own = (view as? UIButton)?.menu?.children.compactMap { $0 as? UIAction }.filter { $0.identifier.rawValue == "reader.playback" } ?? []
                        return own + view.subviews.flatMap { collect($0) }
                    }
                    return container.map { collect($0) } ?? []
                }
                if width < 400 { XCTAssertEqual(playbackMenuActions().count, 1) }
                else { XCTAssertNotNil(mounted?.window) }
                build()
                XCTAssertTrue(container === NovelSpeakerUtility.UpperButtonBarLayout.rightBarCustomView(for: controller.navigationItem))
                XCTAssertTrue(mounted === button(), "Reuse must preserve the mounted button reference")
                let bottom: [UIButton]
                if let c = controller as? Native { bottom = c.createSpeechViewButtonArray(novelID: "fixture", novelType: .UserCreated, aliveButtonSettings: settings, buttonSize: 28, isForBottomBar: true) }
                else { bottom = (controller as! Web).createSpeechViewButtonArray(novelID: "fixture", novelType: .UserCreated, aliveButtonSettings: settings, buttonSize: 28, isForBottomBar: true) }
                let bottomBar = SpeechViewBottomButtonBar(); controller.view.addSubview(bottomBar)
                bottomBar.setButtons(bottom)
                if let c = controller as? Native { c.bottomButtonBar = bottomBar } else { (controller as! Web).bottomButtonBar = bottomBar }
                func generationButton() -> UIButton? { (controller as? Native)?.voicevoxCacheGenerationButtonItem ?? (controller as? Web)?.voicevoxCacheGenerationButtonItem }
                build(); build()
                let retainedGeneration = generationButton()
                let currentContainer = NovelSpeakerUtility.UpperButtonBarLayout.rightBarCustomView(for: controller.navigationItem)
                build()
                XCTAssertTrue(retainedGeneration === generationButton())
                func generation(_ novel: String?) {
                    (controller as? Native)?.syncPreGeneratedAudioControls(generatingNovelID: novel)
                    (controller as? Web)?.syncPreGeneratedAudioControls(generatingNovelID: novel)
                    bottomBar.refreshStateMenus()
                }
                func menuActions(_ view: UIView) -> [UIAction] {
                    ((view as? UIButton)?.menu?.children.compactMap { $0 as? UIAction } ?? []) + view.subviews.flatMap { menuActions($0) }
                }
                for playing in [true, false, true, false] {
                    book.speaker.m_IsSpeaking = playing; sync(); drain()
                    for b in bottom.filter({ $0.accessibilityIdentifier?.hasPrefix("ReaderSkip") == true }) { XCTAssertEqual(b.isEnabled, playing) }
                    if let currentContainer {
                        for action in menuActions(currentContainer).filter({ $0.identifier.rawValue.hasPrefix("ReaderSkip") }) { XCTAssertEqual(action.attributes.contains(.disabled), !playing) }
                    }
                    generation("fixture")
                    XCTAssertTrue(retainedGeneration?.accessibilityTraits.contains(.selected) == true)
                    for b in bottom.filter({ $0.accessibilityIdentifier == "ReaderGenerationBottom" }) { XCTAssertTrue(b.accessibilityTraits.contains(.selected)) }
                    if let currentContainer {
                        for action in menuActions(currentContainer).filter({ $0.identifier.rawValue == "reader.generation" }) { XCTAssertEqual(action.state, .on) }
                    }
                    generation(nil)
                    XCTAssertFalse(retainedGeneration?.accessibilityTraits.contains(.selected) == true)
                    generation("other novel")
                    XCTAssertFalse(retainedGeneration?.accessibilityTraits.contains(.selected) == true)
                }
                window.isHidden = true
            }
        }
    }
    @MainActor func testReaderControlsUseCurrentBookStateForOldCallbacksAndForeground() {
        let root = StorySpeaker.shared, old = StorySpeaker.shared.speaker.m_IsSpeaking
        defer { root.speaker.m_IsSpeaking = old }
        let normal = SpeechViewController(), web = WebSpeechViewController()
        normal.startStopButton = UIButton(); normal.bottomStartStopButton = UIButton()
        web.startStopButton = UIButton(); web.bottomStartStopButton = UIButton()
        root.speaker.m_IsSpeaking = true
        normal.storySpeakerStartSpeechEvent(storyID: "fixture"); web.storySpeakerStartSpeechEvent(storyID: "fixture")
        root.speaker.m_IsSpeaking = false
        normal.storySpeakerStopSpeechEvent(storyID: "fixture"); web.storySpeakerStopSpeechEvent(storyID: "fixture")
        normal.syncReaderPlaybackControls(); web.syncReaderPlaybackControls()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        for button in [normal.startStopButton, normal.bottomStartStopButton, web.startStopButton, web.bottomStartStopButton] { XCTAssertEqual(button?.accessibilityLabel, NSLocalizedString("SpeechViewController_Speak", comment: "")) }
        normal.storySpeakerStopSpeechEvent(storyID: "old"); web.storySpeakerStopSpeechEvent(storyID: "old")
        root.speaker.m_IsSpeaking = true
        normal.syncReaderPlaybackControls(); web.syncReaderPlaybackControls()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        for button in [normal.startStopButton, normal.bottomStartStopButton, web.startStopButton, web.bottomStartStopButton] { XCTAssertEqual(button?.accessibilityLabel, NSLocalizedString("SpeechViewController_Stop", comment: "")) }
    }
    @MainActor func testDemandExhaustionAnnouncesOnceAndStopsBookAndRemoteState() throws {
        let config = Realm.Configuration(inMemoryIdentifier: UUID().uuidString, schemaVersion: RealmUtil.currentSchemaVersion)
        try RealmUtil.withTemporaryRealmForTesting(configuration: config) {
            let root = StorySpeaker.shared, previousStory = StorySpeaker.shared.storyID
            var spoken: [String] = []
            root.storyID = ""; root.announceSpeaker.startForTesting = { spoken.append($0) }
            defer { root.announceSpeaker.StopAnnounce(); root.announceSpeaker.startForTesting = nil; root.storyID = previousStory }
            root.speaker.currentSpeakingLocation = 17; root.speaker.m_IsSpeaking = true
            MPNowPlayingInfoCenter.default().nowPlayingInfo = [MPMediaItemPropertyTitle: "synthetic fixture", MPNowPlayingInfoPropertyPlaybackRate: 1.0]
            root.interruptSpeak(reason: "unrelated error")
            XCTAssertTrue(spoken.isEmpty)
            root.speaker.m_IsSpeaking = true
            let event = UUID()
            root.speaker.interruptSpeakForIrodoriExhaustion(reason: "fixture exhaustion", eventID: event)
            root.interruptSpeakForIrodoriExhaustion(reason: "duplicate", eventID: event)
            XCTAssertEqual(spoken, [NSLocalizedString("IrodoriUI_ExhaustionAnnouncement", comment: "")])
            XCTAssertFalse(root.isPlayng); XCTAssertEqual(root.speaker.currentLocation, 17)
            XCTAssertEqual(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Double, 0)
            let completion = root.announceSpeaker.handler
            RealmUtil.RealmBlock { realm in root.StopSpeech(realm: realm, stopAudioSession: false) }
            XCTAssertNil(root.announceSpeaker.handler)
            root.speaker.m_IsSpeaking = true; completion?()
            XCTAssertTrue(root.isPlayng); XCTAssertEqual(spoken.count, 1)
            root.speaker.m_IsSpeaking = false
        }
    }

    @MainActor func testUnavailableIrodoriStopsActualPipelineForEveryPrimaryAndIndividualCombination() async throws {
        final class Observer: SpeakRangeDelegate {
            var interruptions = 0, completions = 0
            func willSpeakRange(range: NSRange) {}
            func finishSpeak(isCancel: Bool, speechString: String) { completions += 1 }
            func interruptSpeak(reason: String) { interruptions += 1 }
        }
        let previous = UserDefaults.standard.object(forKey: "IrodoriConfiguration")
        defer { if let previous { UserDefaults.standard.set(previous, forKey: "IrodoriConfiguration") } else { UserDefaults.standard.removeObject(forKey: "IrodoriConfiguration") } }
        var config = IrodoriConfiguration.current; config.model = ""; config.reference = ""; config.fallback = false; config.save()
        for primary in ["", "irodori", "missing-" + UUID().uuidString] {
            for alternative in ["", "missing-system-voice"] {
                try await VoicevoxCore.shared.resumeAfterEngineSwitch()
                let text = "unavailable-policy-" + UUID().uuidString
                let observer = Observer(), blocks = SpeechBlockSpeaker()
                blocks.speechBlockArray = [text, "unread next block"].map {
                    CombinedSpeechBlock(block: SpeechBlockInfo(speechText: $0, displayText: $0, voiceIdentifier: primary, locale: "ja-JP", pitch: 1, rate: 1, volume: 0, delay: 0, isMod: false, type: "IRODORI"))
                }
                blocks.currentSpeakingLocation = 17; blocks.m_IsSpeaking = true; blocks.delegate = observer
                let speaker = VoicevoxSpeaker(styleId: IrodoriConfiguration.styleID)
                speaker.irodoriVoiceIdentifier = primary; speaker.individualFallbackVoiceIdentifier = alternative
                speaker.allowsStandardFallback = false; speaker.delegate = blocks
                speaker.performSpeech(text: text)
                for _ in 0..<200 { if observer.interruptions > 0 { break }; try await Task.sleep(nanoseconds: 10_000_000) }
                XCTAssertEqual(observer.interruptions, 1); XCTAssertEqual(observer.completions, 0)
                XCTAssertEqual(blocks.currentBlockIndex, 0); XCTAssertEqual(blocks.currentLocation, 17)
                XCTAssertFalse(blocks.m_IsSpeaking)
                speaker.Stop()
            }
        }
    }
    func testGlobalPolicyCoversLegacyAndUUIDWithoutLosingIndividualChoice() throws {
        let previous = UserDefaults.standard.object(forKey: "IrodoriConfiguration")
        defer { if let previous { UserDefaults.standard.set(previous, forKey: "IrodoriConfiguration") } else { UserDefaults.standard.removeObject(forKey: "IrodoriConfiguration") } }
        for enabled in [false, true] {
            var config = IrodoriConfiguration.current; config.fallback = enabled; config.save()
            for primary in ["", "irodori", "test-primary-uuid"] {
                for alternative in ["", "missing-system-voice"] {
                    let speaker = VoicevoxSpeaker(styleId: IrodoriConfiguration.styleID)
                    speaker.irodoriVoiceIdentifier = primary; speaker.individualFallbackVoiceIdentifier = alternative; speaker.fallbackLanguage = "en-US"
                    XCTAssertEqual(VoicevoxSpeaker.irodoriFailureAction(error: IrodoriFailure(message: "unavailable"), usesSystemVoice: IrodoriConfiguration.current.fallback), enabled ? .systemVoice : .stop)
                    XCTAssertEqual(VoicevoxSpeaker.irodoriFailureAction(error: CancellationError(), usesSystemVoice: enabled), .cancel)
                    if enabled {
                        let selected = try XCTUnwrap(speaker.makeConfiguredFallbackSpeaker(standard: SpeakerSetting(type: "IRODORI", voiceIdentifier: "another-native-voice")) as? Speaker)
                        let expected = SystemVoiceSelection.individualFallbackVoice(identifier: alternative, language: "en-US")
                        XCTAssertEqual(selected.voice.identifier, expected.identifier)
                    }
                    XCTAssertEqual(speaker.irodoriVoiceIdentifier, primary)
                    XCTAssertEqual(speaker.individualFallbackVoiceIdentifier, alternative)
                }
            }
        }
    }
    func testGlobalStopDoesNotInvalidateOrBypassCachedIrodoriAudio() async throws {
        let previous = UserDefaults.standard.object(forKey: "IrodoriConfiguration")
        defer { if let previous { UserDefaults.standard.set(previous, forKey: "IrodoriConfiguration") } else { UserDefaults.standard.removeObject(forKey: "IrodoriConfiguration") } }
        let core = VoicevoxCore.shared; try await core.resumeAfterEngineSwitch()
        let text = "policy-cache-" + UUID().uuidString, voice = "missing-" + UUID().uuidString
        let data = try IrodoriRuntime.wav([Float](repeating: 0, count: 480), rate: 48000)
        let key = VoicevoxCore.cacheKey(text: text, styleId: IrodoriConfiguration.styleID, voiceIdentifier: voice)
        core.audioProvider.storeToMemory(key: key, data: data)
        for enabled in [false, true] {
            var config = IrodoriConfiguration.current; config.fallback = enabled; config.save()
            XCTAssertEqual(key, VoicevoxCore.cacheKey(text: text, styleId: IrodoriConfiguration.styleID, voiceIdentifier: voice))
            let hit = try await core.synthesize(text: text, styleId: IrodoriConfiguration.styleID, voiceIdentifier: voice)
            XCTAssertEqual(hit, data)
        }
    }
    func testIndividualFallbackExplanationTracksGlobalPolicy() {
        let previous = UserDefaults.standard.object(forKey: "IrodoriConfiguration")
        defer { if let previous { UserDefaults.standard.set(previous, forKey: "IrodoriConfiguration") } else { UserDefaults.standard.removeObject(forKey: "IrodoriConfiguration") } }
        for enabled in [false, true] {
            var config = IrodoriConfiguration.current; config.fallback = enabled; config.save()
            let text = IrodoriSystemFallbackViewController.rowDescription("missing-system-voice", language: "ja-JP")
            XCTAssertTrue(text.contains(NSLocalizedString("IrodoriUI_FallbackShortHelp", comment: "")))
            XCTAssertEqual(text.contains(NSLocalizedString("IrodoriUI_FallbackStoppedHelp", comment: "")), !enabled)
        }
        XCTAssertEqual(IrodoriSystemFallbackViewController.selectionText("", language: "ja-JP"), NSLocalizedString("IrodoriFallback_Inherit", comment: ""))
    }
    func testIndividualFallbackCopyBackupAndMissingCloudFieldRemainCompatible() throws {
        let config = Realm.Configuration(inMemoryIdentifier: UUID().uuidString, schemaVersion: RealmUtil.currentSchemaVersion)
        let db = try Realm(configuration: config)
        let setting = try RealmSpeakerSetting.create(realm: db, displayName: "個別代替の設定")
        try db.write { setting.type = "IRODORI"; setting.voiceIdentifier = UUID().uuidString; setting.irodoriFallbackVoiceIdentifier = "missing-system-voice" }
        let id = setting.name, primary = setting.voiceIdentifier
        let copy = try Realm(configuration: .init(inMemoryIdentifier: UUID().uuidString, schemaVersion: RealmUtil.currentSchemaVersion))
        try RealmToRealmCopyTool.CopySpeakerSetting(from: db, to: copy, progress: { _ in })
        XCTAssertEqual(copy.object(ofType: RealmSpeakerSetting.self, forPrimaryKey: id)?.irodoriFallbackVoiceIdentifier, "missing-system-voice")
        let sync = SpeakerDisplayNameSyncObject(configuration: config)
        let old = setting.record; old["irodoriFallbackVoiceIdentifier"] = nil; old["volume"] = NSNumber(value: Float(0.61))
        sync.add(record: old); db.refresh()
        XCTAssertEqual(setting.irodoriFallbackVoiceIdentifier, "missing-system-voice"); XCTAssertEqual(setting.volume, 0.61, accuracy: 0.001)
        let cleared = setting.record; cleared["irodoriFallbackVoiceIdentifier"] = "" as CKRecordValue
        sync.add(record: cleared); db.refresh(); XCTAssertEqual(setting.irodoriFallbackVoiceIdentifier, "")
        try db.write { setting.irodoriFallbackVoiceIdentifier = "second-system-voice" }
        let legacy: [String: Any] = ["name": id, "type": "IRODORI", "voiceIdentifier": primary, "locale": "ja-JP"]
        try RealmUtil.withTemporaryRealmForTesting(configuration: config) {
            NovelSpeakerUtility.RestoreSpeakerSettings_V_2_0_0(speakerArray: [legacy] as NSArray, defaultSpeakerSettingID: "unrelated-default", progressUpdate: { _ in })
        }
        XCTAssertEqual(setting.irodoriFallbackVoiceIdentifier, "second-system-voice"); XCTAssertEqual(setting.voiceIdentifier, primary); XCTAssertEqual(setting.name, id)
    }
    func testIndividualFallbackTravelsThroughPiecesAndPreventsPolicyMixing() {
        let setting = RealmSpeakerSetting(); setting.type = "IRODORI"; setting.voiceIdentifier = "primary"; setting.irodoriFallbackVoiceIdentifier = "system-A"
        let value = SpeakerSetting(from: setting)
        let pieces = StoryTextClassifier.generateBlockFromSpeechMod(text: String(repeating: "架空の本文。", count: 40), indexedSpeechModArray: [:], speakerSetting: value, waitConfig: nil)
        XCTAssertTrue(pieces.allSatisfy { $0.fallbackVoiceIdentifier == "system-A" })
        let combined = StoryTextClassifier.ConcatinateSameVoiceSettingSpeechBlock(speechBlockArray: pieces, moreSplitMinimumLetterCount: 200, splitTargetLastLetters: ["。"])
        XCTAssertTrue(combined.allSatisfy { $0.fallbackVoiceIdentifier == "system-A" })
        let first = pieces[0]
        var different = first; different.fallbackVoiceIdentifier = "system-B"
        let block = CombinedSpeechBlock(block: first)
        XCTAssertFalse(block.Add(block: different))
        different = SpeechBlockInfo(speechText: "。", displayText: "。", voiceIdentifier: "primary", locale: "ja-JP", pitch: 1, rate: 0.5, volume: 1, delay: 0.2, isMod: false, type: "IRODORI", fallbackVoiceIdentifier: "system-B")
        XCTAssertFalse(block.AbsorbTrailingDelayBlock(block: different))
    }
    func testExplicitIrodoriFallbackBypassesDefaultNativeEngineAndRetainsPrimaryID() throws {
        let speaker = VoicevoxSpeaker(styleId: IrodoriConfiguration.styleID)
        speaker.irodoriVoiceIdentifier = "primary-fixed-id"
        speaker.individualFallbackVoiceIdentifier = "missing-system-voice"
        speaker.fallbackLanguage = "ja-JP"
        speaker.pitch = 1.12; speaker.rate = 0.43; speaker.volume = 0.37; speaker.delay = 0.21
        let selected = speaker.makeConfiguredFallbackSpeaker(standard: SpeakerSetting(type: "VOICEVOX", voiceIdentifier: "1"))
        XCTAssertEqual(selected.pitch, 1.12, accuracy: 0.001); XCTAssertEqual(selected.rate, IrodoriFallbackRate.systemRate(from: 0.43), accuracy: 0.001)
        XCTAssertEqual(selected.volume, 0.37, accuracy: 0.001); XCTAssertEqual(selected.delay, 0.21, accuracy: 0.001)
        XCTAssertTrue(selected is Speaker)
        XCTAssertEqual(speaker.irodoriVoiceIdentifier, "primary-fixed-id")
        XCTAssertEqual(speaker.individualFallbackVoiceIdentifier, "missing-system-voice")
        XCTAssertTrue(SystemVoiceSelection.languageMatches("ja_JP", "ja-JP"))
        XCTAssertFalse(SystemVoiceSelection.languageMatches("en-US", "ja-JP"))
        if let foreign = SystemVoiceSelection.availableVoices().first(where: { !SystemVoiceSelection.languageMatches($0.language, "ja-JP") }), SystemVoiceSelection.availableVoices().contains(where: { SystemVoiceSelection.languageMatches($0.language, "ja-JP") }) {
            XCTAssertTrue(SystemVoiceSelection.languageMatches(SystemVoiceSelection.individualFallbackVoice(identifier: foreign.identifier, language: "ja-JP").language, "ja-JP"))
        }
    }

    func testIndividualFallbackFileRealmReopenPreservesUUIDAndChoice() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("FallbackPersistence-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = Realm.Configuration(fileURL: root.appendingPathComponent("fixture.realm"), schemaVersion: RealmUtil.currentSchemaVersion)
        let id = UUID().uuidString, primary = UUID().uuidString
        try autoreleasepool {
            let realm = try Realm(configuration: config)
            let setting = RealmSpeakerSetting(); setting.name = id; setting.type = "IRODORI"
            setting.voiceIdentifier = primary; setting.irodoriFallbackVoiceIdentifier = "unavailable-system-choice"
            try realm.write { realm.add(setting) }
        }
        try autoreleasepool {
            let realm = try Realm(configuration: config)
            let setting = try XCTUnwrap(realm.object(ofType: RealmSpeakerSetting.self, forPrimaryKey: id))
            XCTAssertEqual(setting.voiceIdentifier, primary); XCTAssertEqual(setting.irodoriFallbackVoiceIdentifier, "unavailable-system-choice")
            let updated = setting.record; updated["irodoriFallbackVoiceIdentifier"] = "new-remote-system-choice" as CKRecordValue
            SpeakerDisplayNameSyncObject(configuration: config).add(record: updated); realm.refresh()
            XCTAssertEqual(setting.irodoriFallbackVoiceIdentifier, "new-remote-system-choice"); XCTAssertEqual(setting.voiceIdentifier, primary)
        }
    }

    private func captureTrace(_ operation: () async throws -> Void) async throws -> String {
        let pipe = Pipe(), original = dup(STDOUT_FILENO)
        XCTAssertGreaterThanOrEqual(original, 0)
        guard original >= 0 else { return "" }
        fflush(stdout); dup2(pipe.fileHandleForWriting.fileDescriptor, STDOUT_FILENO)
        var failure: Error?
        do { try await operation() } catch { failure = error }
        fflush(stdout); dup2(original, STDOUT_FILENO); close(original)
        pipe.fileHandleForWriting.closeFile()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        if let failure { throw failure }
        return String(decoding: data, as: UTF8.self)
    }
    func testDebugConsoleCacheReuseDoesNotClaimNativeSynthesis() async throws {
        let core = VoicevoxCore.shared
        try await core.resumeAfterEngineSwitch()
        let previous = core.diskCacheContext
        let novel = "trace-test-" + UUID().uuidString, voice = UUID().uuidString
        defer { core.setDiskCacheContext(novelID: previous?.novelID, chapterNumber: previous?.chapterNumber ?? 1); VoicevoxDiskCacheStore.shared.remove(novelID: novel) }
        let wav = try IrodoriRuntime.wav([Float](repeating: 0, count: 480), rate: 48000)
        let memoryText = "人工のメモリ再利用。", diskText = "人工のディスク再利用。"
        core.audioProvider.storeToMemory(key: VoicevoxCore.cacheKey(text: memoryText, styleId: IrodoriConfiguration.styleID, voiceIdentifier: voice), data: wav)
        let diskKey = VoicevoxCore.cacheKey(text: diskText, styleId: IrodoriConfiguration.styleID, voiceIdentifier: voice)
        try VoicevoxDiskCacheStore.shared.store(novelID: novel, chapterNumber: 1, key: diskKey, data: wav, durationSeconds: 0.01, area: .temporary)
        core.setDiskCacheContext(novelID: novel, chapterNumber: 1)
        let output = try await captureTrace {
            let memory = try await core.synthesize(text: memoryText, styleId: IrodoriConfiguration.styleID, voiceIdentifier: voice)
            let disk = try await core.synthesize(text: diskText, styleId: IrodoriConfiguration.styleID, voiceIdentifier: voice)
            XCTAssertEqual(memory, wav); XCTAssertEqual(disk, wav)
        }
        XCTAssertTrue(output.contains("[IrodoriTrace]")); XCTAssertTrue(output.contains("source=memory")); XCTAssertTrue(output.contains("source=disk"))
        XCTAssertFalse(output.contains("native_begin"))
        XCTAssertEqual(VoicevoxCore.cacheKey(text: diskText, styleId: IrodoriConfiguration.styleID, voiceIdentifier: voice), diskKey)
    }

    private actor Backend: IrodoriVoicePreparing {
        let delay: UInt64
        var options: IrodoriVoiceCapabilities?
        func setOptions(_ value: IrodoriVoiceCapabilities) { options = value }
        let auditionFails: Bool
        var preparations = 0
        var recipe: IrodoriVoiceGenerationRecipe?
        func setRecipe(_ value: IrodoriVoiceGenerationRecipe) { recipe = value }
        var modelMissing = false
        func setModelMissing(_ value: Bool) { modelMissing = value }
        var lastGeneration: IrodoriVoiceGenerationParameters?
        var auditionText = ""
        func lastAuditionText() -> String { auditionText }
        let fixture: IrodoriVoiceRegistrationUITestFixture.Backend
        init(delay: UInt64 = 0, options: IrodoriVoiceCapabilities? = nil, auditionFails: Bool = false) { self.delay = delay; self.options = options; self.auditionFails = auditionFails; fixture = .init(delay: delay) }
        func capabilities() async throws -> IrodoriVoiceCapabilities { if modelMissing { throw IrodoriAssetFailure(code: "model") }; if let options { return options }; return try await fixture.capabilities() }
        func prepare(source: URL?, generation: IrodoriVoiceGenerationParameters?, directory: URL) async throws -> IrodoriPreparedVoice {
            preparations += 1; lastGeneration = generation
            var result = try await fixture.prepare(source: source, generation: generation, directory: directory)
            if generation != nil { result.generationRecipe = recipe }
            return result
        }
        func audition(voice: URL?, identifier: String?, text: String) async throws -> Data { auditionText = text; if auditionFails { throw IrodoriAssetFailure(code: "fixture-preview-failure") }; return try await fixture.audition(voice: voice, identifier: identifier, text: text) }
        nonisolated func cancel() {}
        func count() -> Int { preparations }
        func generation() -> IrodoriVoiceGenerationParameters? { lastGeneration }
    }
    private actor DeferredEncodingBackend: IrodoriVoicePreparing {
        private let fixture = IrodoriVoiceRegistrationUITestFixture.Backend()
        private(set) var conversionCount = 0
        private(set) var auditionUsedEncodedVoice = false
        func capabilities() async throws -> IrodoriVoiceCapabilities { try await fixture.capabilities() }
        func prepare(source: URL?, generation: IrodoriVoiceGenerationParameters?, directory: URL) async throws -> IrodoriPreparedVoice {
            var draft = try await fixture.prepare(source: source, generation: generation, directory: directory)
            try FileManager.default.removeItem(at: draft.voice)
            draft.needsVoiceEncoding = true
            return draft
        }
        func finishVoiceEncoding(_ candidate: IrodoriPreparedVoice) async throws -> IrodoriPreparedVoice {
            conversionCount += 1
            try await Task.sleep(nanoseconds: 150_000_000)
            try IrodoriVoiceRegistrationUITestFixture.gguf(voice: true).write(to: candidate.voice, options: .atomic)
            var result = candidate
            result.needsVoiceEncoding = false
            return result
        }
        func audition(voice: URL?, identifier: String?, text: String) async throws -> Data {
            auditionUsedEncodedVoice = voice.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
            return try await fixture.audition(voice: voice, identifier: identifier, text: text)
        }
        nonisolated func cancel() {}
    }

    @MainActor private final class Fixture {
        let root: URL
        let model: URL
        let realm: Realm
        let store: IrodoriVoiceAssetStore
        let viewModel: IrodoriVoiceRegistrationModel
        let previous: Any?
        init(backend: IrodoriVoicePreparing, isForeground: @escaping () -> Bool = { UIApplication.shared.applicationState == .active }) throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: IrodoriConfiguration.directory, withIntermediateDirectories: true)
            model = IrodoriConfiguration.directory.appendingPathComponent("registration-unit-" + UUID().uuidString + ".gguf")
            try IrodoriVoiceRegistrationUITestFixture.gguf(voice: false).write(to: model)
            previous = UserDefaults.standard.object(forKey: "IrodoriConfiguration")
            IrodoriConfiguration(model: model.lastPathComponent, reference: "", instructions: "再生時の既存設定").save()
            realm = try Realm(configuration: .init(inMemoryIdentifier: UUID().uuidString, objectTypes: [RealmSpeakerSetting.self, RealmIrodoriVoiceAsset.self, CreamAsset.self, RealmManualDialoguePerson.self, RealmManualDialogueChapterAssignments.self, RealmGlobalState.self, RealmNovel.self]))
            let speaker = RealmSpeakerSetting(); speaker.name = "fixture"; speaker.type = "IRODORI"; speaker.voiceIdentifier = "irodori"
            let localRealm = realm
            try localRealm.write { localRealm.add(speaker) }
            store = IrodoriVoiceAssetStore(originalsDirectory: root.appendingPathComponent("originals")); store.refresh(realm: realm)
            let config = realm.configuration
            viewModel = IrodoriVoiceRegistrationModel(speakerID: "fixture", backend: backend, store: store, realmProvider: { try Realm(configuration: config) }, isForeground: isForeground)
        }
        func cleanup() {
            viewModel.close()
            realm.refresh()
            for object in realm.objects(RealmIrodoriVoiceAsset.self) { if let path = object.voiceFile?.filePath { try? FileManager.default.removeItem(at: path) } }
            try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: model)
            if let previous { UserDefaults.standard.set(previous, forKey: "IrodoriConfiguration") } else { UserDefaults.standard.removeObject(forKey: "IrodoriConfiguration") }
        }
    }
    @MainActor func testMissingModelNoticeClearsWhenReturningAfterModelSetup() async throws {
        let backend = Backend(); await backend.setModelMissing(true)
        let fixture = try Fixture(backend: backend); defer { fixture.cleanup() }
        fixture.viewModel.activate()
        try await wait { fixture.viewModel.needsModelSetup }
        XCTAssertNil(fixture.viewModel.capabilities)
        fixture.viewModel.caption = "入力した説明\n二行目"; fixture.viewModel.seed = "42"
        fixture.viewModel.close()
        await backend.setModelMissing(false)
        fixture.viewModel.activate()
        try await wait { fixture.viewModel.capabilities != nil && !fixture.viewModel.needsModelSetup }
        XCTAssertEqual(fixture.viewModel.caption, "入力した説明\n二行目")
        // Existing reset of generation defaults is capability-driven; caption is retained.
        XCTAssertFalse(fixture.viewModel.needsModelSetup)
    }
    @MainActor private func wait(_ condition: @escaping () -> Bool) async throws {
        for _ in 0..<300 { if condition() { return }; try await Task.sleep(nanoseconds: 10_000_000) }
        XCTFail("UI model did not settle")
    }
    func testStandardSpeakerRenameRejectedByIDWhileLiteralStandardNameCanRename() throws {
        let db=try Realm(configuration:.init(inMemoryIdentifier:UUID().uuidString,schemaVersion:RealmUtil.currentSchemaVersion))
        try NovelSpeakerUtility.repairRequiredSettings(realm:db)
        let standard=try XCTUnwrap(RealmGlobalState.GetInstanceWith(realm:db)?.defaultSpeakerWith(realm:db)),id=standard.name
        try db.write {
            standard.displayName="過去の標準名"
            let person=RealmManualDialoguePerson();person.id="standard-person";person.speakerID=id;db.add(person)
            var assignment=ManualDialogueAssignment();assignment.id="standard-assignment";assignment.novelID="standard-fixture";assignment.chapterNumber=1;assignment.length=1;assignment.kind="speaker";assignment.speakerID=id;try FixtureDialogue.insert(assignment,in:db)
        }
        XCTAssertThrowsError(try RealmSpeakerSetting.rename(realm:db,id:id,displayName:"変更禁止"))
        XCTAssertEqual(standard.displayName,"過去の標準名");XCTAssertEqual(standard.name,id)
        XCTAssertEqual(RealmSpeakerSetting.selectionLabels(realm:db)[id],"標準：過去の標準名")
        let ordinary=try RealmSpeakerSetting.create(realm:db,displayName:"標準"),otherID=ordinary.name
        try RealmSpeakerSetting.rename(realm:db,id:otherID,displayName:"一般設定の改名")
        XCTAssertEqual(ordinary.displayTitle,"一般設定の改名")
        try db.write {RealmGlobalState.GetInstanceWith(realm:db)!.defaultSpeakerID=otherID}
        XCTAssertThrowsError(try db.write {try RealmSpeakerSetting.rename(realm:db,id:otherID,displayName:"昇格後は禁止")})
        XCTAssertEqual(ordinary.displayTitle,"一般設定の改名")
        try RealmSpeakerSetting.rename(realm:db,id:id,displayName:"標準を外れたので変更可")
        XCTAssertEqual(db.objects(RealmManualDialoguePerson.self).first?.speakerID,id)
        XCTAssertEqual(FixtureDialogue.rows(db,"standard-fixture").first?.speakerID,id)
        XCTAssertEqual(RealmGlobalState.GetInstanceWith(realm:db)?.defaultSpeakerID,otherID)
    }

    func testUnnamedUUIDStandardUsesDefaultLabelWithoutChangingStoredSetting() throws {
        let db = try Realm(configuration: .init(inMemoryIdentifier: UUID().uuidString, schemaVersion: RealmUtil.currentSchemaVersion))
        try NovelSpeakerUtility.repairRequiredSettings(realm: db)
        let standard = try XCTUnwrap(RealmGlobalState.GetInstanceWith(realm: db)?.defaultSpeakerWith(realm: db))
        let id = standard.name
        XCTAssertNotNil(UUID(uuidString: id))
        let voiceID = standard.voiceIdentifier
        let defaultTitle = NSLocalizedString("CoreDataToRealmTool_DefaultSpeaker", bundle: Bundle(for: NovelDetailViewController.self), comment: "")
        try db.write { standard.displayName = "  " }
        XCTAssertEqual(RealmSpeakerSetting.selectionLabels(realm: db)[id], defaultTitle)
        XCTAssertEqual(standard.displayTitle(standardID: id), defaultTitle)
        XCTAssertEqual(standard.displayTitle(standardID: nil), id)
        let summary = SpeakerSettingsSummary(setting: standard, standardID: id, engine: "Irodori-TTS", voice: "Test voice", people: [])
        XCTAssertEqual(summary.id, id)
        XCTAssertEqual(summary.title, defaultTitle)
        XCTAssertEqual(summary.accessibilityTitle, defaultTitle)
        XCTAssertTrue(summary.matches([SpeakerSettingsSummary.fold(defaultTitle)]))
        XCTAssertFalse(summary.matches([SpeakerSettingsSummary.fold(id)]))
        XCTAssertEqual(SpeakerAICandidate(standard, realm: db, standardID: id).title, defaultTitle)
        XCTAssertEqual(SpeakerSettingsSummary(setting: standard, standardID: "other", engine: "", voice: "", people: []).title, id)
        XCTAssertEqual(standard.name, id)
        XCTAssertEqual(standard.voiceIdentifier, voiceID)
        XCTAssertEqual(standard.displayName, "  ")
        try db.write { standard.displayName = "過去の標準名" }
        let named = SpeakerSettingsSummary(setting: standard, standardID: id, engine: "", voice: "", people: [])
        XCTAssertEqual(named.name, "過去の標準名")
        XCTAssertEqual(named.title, standard.markedDisplayTitle(standardID: id))
        XCTAssertEqual(named.accessibilityTitle, standard.markedDisplayTitle(standardID: id, forAccessibility: true))
    }

    func testDefaultConversationSeedKeepsLegacyIDsAndPreservesExistingChanges() throws {
        let db=try Realm(configuration:.init(inMemoryIdentifier:UUID().uuidString,schemaVersion:RealmUtil.currentSchemaVersion))
        try db.write {
            let legacy=RealmSpeakerSetting();legacy.name="会話文";legacy.displayName="利用者が改名した会話";legacy.pitch=0.88;db.add(legacy)
            let reused=NovelSpeakerUtility.conversationSpeakerForDefaultSeed(realm:db,title:"会話文",pitch:1.5)
            XCTAssertEqual(reused.name,"会話文");XCTAssertEqual(reused.displayTitle,"利用者が改名した会話");XCTAssertEqual(reused.pitch,0.88,accuracy:0.001)
            let fresh=NovelSpeakerUtility.conversationSpeakerForDefaultSeed(realm:db,title:"会話文2",pitch:1.2)
            XCTAssertEqual(fresh.name,"会話文2");XCTAssertEqual(fresh.displayTitle,"会話文2");db.add(fresh)
            XCTAssertEqual(NovelSpeakerUtility.conversationSpeakerForDefaultSeed(realm:db,title:"会話文2",pitch:1.2).name,fresh.name)
        }
        XCTAssertEqual(db.objects(RealmSpeakerSetting.self).count,2)
    }

    func testPublicBackupRestoresOverSeededConversationSpeakersWithoutDuplicates() throws {
        for titles in [["会話文", "会話文 2"], ["Conversation 1", "Conversation 2"]] {
            let configuration = Realm.Configuration(inMemoryIdentifier: UUID().uuidString, schemaVersion: RealmUtil.currentSchemaVersion)
            let db = try Realm(configuration: configuration)
            try db.write {
                db.add(NovelSpeakerUtility.conversationSpeakerForDefaultSeed(realm: db, title: titles[0], pitch: 1.5))
                db.add(NovelSpeakerUtility.conversationSpeakerForDefaultSeed(realm: db, title: titles[1], pitch: 1.2))
            }
            let manual = try RealmSpeakerSetting.create(realm: db, displayName: "利用者が追加した話者")
            XCTAssertNotNil(UUID(uuidString: manual.name))
            let speakers: [[String: Any]] = titles.map {
                ["name": $0, "type": "AVSpeechSynthesizer", "voiceIdentifier": "backup-voice",
                 "locale": "ja-JP", "pitch": 0.9, "rate": 0.4]
            }
            let sections: [[String: Any]] = [
                ["name": titles[0], "speakerID": titles[0], "startText": "「", "endText": "」"],
                ["name": titles[1], "speakerID": titles[1], "startText": "『", "endText": "』"]
            ]
            for _ in 0..<2 {
                RealmUtil.withTemporaryRealmForTesting(configuration: configuration) {
                    NovelSpeakerUtility.RestoreSpeechSectionConfig_V_2_0_0(sectionConfigArray: sections as NSArray, progressUpdate: { _ in })
                    NovelSpeakerUtility.RestoreSpeakerSettings_V_2_0_0(speakerArray: speakers as NSArray, defaultSpeakerSettingID: "standard", progressUpdate: { _ in })
                }
                XCTAssertEqual(db.objects(RealmSpeakerSetting.self).count, 3)
                for title in titles {
                    let restored = try XCTUnwrap(db.object(ofType: RealmSpeakerSetting.self, forPrimaryKey: title))
                    XCTAssertEqual(restored.displayTitle, title)
                    XCTAssertEqual(restored.pitch, 0.9, accuracy: 0.001)
                    XCTAssertEqual(restored.rate, 0.4, accuracy: 0.001)
                    XCTAssertEqual(restored.voiceIdentifier, "backup-voice")
                    XCTAssertEqual(db.object(ofType: RealmSpeechSectionConfig.self, forPrimaryKey: title)?.speakerID, restored.name)
                }
            }
        }
    }

    func testDisplayNameMissingCloudFieldKeepsLocalLabelWithoutNetwork() throws {
        let config=Realm.Configuration(inMemoryIdentifier:UUID().uuidString,schemaVersion:RealmUtil.currentSchemaVersion)
        let db=try Realm(configuration:config)
        let setting=try RealmSpeakerSetting.create(realm:db,displayName:"端末で改名した表示名")
        let id=setting.name
        let oldRecord=setting.record;oldRecord["displayName"]=nil;oldRecord["rate"]=NSNumber(value:Float(0.72));oldRecord["volume"]=NSNumber(value:Float(0.64));oldRecord["voiceIdentifier"]="47" as CKRecordValue;oldRecord["type"]="VOICEVOX" as CKRecordValue
        // Reproduce the unwrapped library behavior locally. No SyncEngine or transport is created.
        let legacy=SyncObject<RealmSpeakerSetting,Object,Object,Object>(realmConfiguration:config,type:RealmSpeakerSetting.self)
        legacy.add(record:oldRecord);db.refresh()
        XCTAssertEqual(db.object(ofType:RealmSpeakerSetting.self,forPrimaryKey:id)?.displayName,"")
        try RealmSpeakerSetting.rename(realm:db,id:id,displayName:"端末で改名した表示名")
        let safe=SpeakerDisplayNameSyncObject(configuration:config)
        safe.add(record:oldRecord);db.refresh()
        let updated=try XCTUnwrap(db.object(ofType:RealmSpeakerSetting.self,forPrimaryKey:id))
        XCTAssertEqual(updated.displayName,"端末で改名した表示名");XCTAssertEqual(updated.rate,0.72,accuracy:0.001)
        XCTAssertEqual(updated.name,id);XCTAssertEqual(updated.volume,0.64,accuracy:0.001)
        XCTAssertEqual(updated.voiceIdentifier,"47");XCTAssertEqual(updated.type,"VOICEVOX")
        let empty=updated.record;empty["displayName"]="" as CKRecordValue
        safe.add(record:empty);db.refresh();XCTAssertEqual(updated.displayName,"");XCTAssertEqual(updated.displayTitle,id)
        let named=updated.record;named["displayName"]="別端末からの表示名" as CKRecordValue
        safe.add(record:named);db.refresh();XCTAssertEqual(updated.displayName,"別端末からの表示名")
        let unknown=CKRecord(recordType:RealmSpeakerSetting.recordType,recordID:CKRecord.ID(recordName:"従来ID",zoneID:updated.recordID.zoneID))
        for key in updated.record.allKeys() where key != "displayName" {unknown[key]=updated.record[key]}
        unknown["name"]="従来ID" as CKRecordValue
        safe.add(record:unknown);db.refresh()
        XCTAssertEqual(db.object(ofType:RealmSpeakerSetting.self,forPrimaryKey:"従来ID")?.displayTitle,"従来ID")
    }

    func testDisplayNameSchema24MigrationPreservesEveryID() throws {
        let source=try XCTUnwrap(Bundle(for:Self.self).url(forResource:"SpeakerDisplayNameSchema24",withExtension:"fixture"))
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer {try? FileManager.default.removeItem(at:root)}
        let url=root.appendingPathComponent("migration.realm");try FileManager.default.copyItem(at:source,to:url)
        let db=try Realm(configuration:.init(fileURL:url,schemaVersion:RealmUtil.currentSchemaVersion,migrationBlock:RealmUtil.MigrateFunc))
        let speaker=try XCTUnwrap(db.object(ofType:RealmSpeakerSetting.self,forPrimaryKey:"旧設定"))
        XCTAssertEqual(speaker.displayName,"");XCTAssertEqual(speaker.displayTitle,"旧設定");XCTAssertEqual(speaker.irodoriFallbackVoiceIdentifier,"")
        XCTAssertTrue(try XCTUnwrap(db.object(ofType:RealmSpeakerSetting.self,forPrimaryKey:"削除済み旧設定")).isDeleted)
        XCTAssertThrowsError(try RealmSpeakerSetting.rename(realm:db,id:speaker.name,displayName:"新しい表示名"))
        XCTAssertEqual(speaker.name,"旧設定");XCTAssertEqual(speaker.displayTitle,"旧設定")
        XCTAssertEqual(db.objects(RealmGlobalState.self).first?.defaultSpeakerID,"旧設定")
        XCTAssertEqual(db.objects(RealmNovel.self).first?.defaultSpeakerID,"旧設定")
        XCTAssertEqual(db.objects(RealmSpeechSectionConfig.self).first?.speakerID,"旧設定")
        XCTAssertEqual(db.objects(RealmManualDialoguePerson.self).first?.speakerID,"旧設定")
        XCTAssertTrue(db.objects(RealmManualDialogueChapterAssignments.self).isEmpty)
        XCTAssertEqual(speaker.voiceIdentifier,"legacy-voice")
    }
    func testDisplayNameUUIDCreationValidationCopyAndStableCache() throws {
        let db=try Realm(configuration:.init(inMemoryIdentifier:UUID().uuidString,schemaVersion:RealmUtil.currentSchemaVersion))
        try db.write {let old=RealmSpeakerSetting();old.name="既存のID";db.add(old)}
        XCTAssertThrowsError(try RealmSpeakerSetting.create(realm:db,displayName:"既存のID"))
        try RealmSpeakerSetting.rename(realm:db,id:"既存のID",displayName:"旧設定の新表示")
        let reusedLabel=try RealmSpeakerSetting.create(realm:db,displayName:"既存のID")
        XCTAssertNotEqual(reusedLabel.name,"既存のID")
        XCTAssertEqual(db.object(ofType:RealmSpeakerSetting.self,forPrimaryKey:"既存のID")?.displayTitle,"旧設定の新表示")
        let first=try RealmSpeakerSetting.create(realm:db,displayName:"  話者10  ")
        XCTAssertNotNil(UUID(uuidString:first.name));XCTAssertEqual(first.displayTitle,"話者10")
        let id=first.name,key=VoicevoxDiskCacheStore.key(text:"架空の台詞",styleId:2)
        XCTAssertThrowsError(try RealmSpeakerSetting.create(realm:db,displayName:"話者10"))
        XCTAssertThrowsError(try RealmSpeakerSetting.create(realm:db,displayName:" \n "))
        let other=try RealmSpeakerSetting.create(realm:db,displayName:"話者2")
        XCTAssertEqual(db.objects(RealmSpeakerSetting.self).filter {[$0.name].contains(id) || $0.name == other.name}.sorted(by:RealmSpeakerSetting.displayPrecedes).map(\.name),[other.name,id])
        XCTAssertThrowsError(try RealmSpeakerSetting.rename(realm:db,id:id,displayName:"話者2"))
        XCTAssertThrowsError(try RealmSpeakerSetting.rename(realm:db,id:id,displayName:""))
        try RealmSpeakerSetting.rename(realm:db,id:id,displayName:"別の名前")
        XCTAssertEqual(first.name,id);XCTAssertEqual(first.displayTitle,"別の名前")
        XCTAssertEqual(first.record.recordID.recordName,id)
        XCTAssertEqual(first.record["displayName"] as? String,"別の名前")
        XCTAssertEqual(VoicevoxDiskCacheStore.key(text:"架空の台詞",styleId:2),key)
        try db.write {other.isDeleted=true}
        let replacement=try RealmSpeakerSetting.create(realm:db,displayName:"話者2")
        XCTAssertNotEqual(replacement.name,other.name)
        XCTAssertThrowsError(try RealmSpeakerSetting.rename(realm:db,id:other.name,displayName:"削除を戻さない"))
        try db.write {let imported=RealmSpeakerSetting.newSetting(displayName:"別の名前");db.add(imported)}
        let labels=RealmSpeakerSetting.selectionLabels(realm:db)
        XCTAssertEqual(Set(labels.values).count,labels.count)
        let localizedSuffixes = (1...2).map { String(format: NSLocalizedString("SpeakerSetting_DuplicateDisplayNameSuffix", comment: ""), $0) }
        XCTAssertTrue(localizedSuffixes.contains { labels[id]?.hasSuffix($0) == true })
        XCTAssertFalse(labels[id]?.contains(id) == true)
        let target=try Realm(configuration:.init(inMemoryIdentifier:UUID().uuidString,schemaVersion:RealmUtil.currentSchemaVersion))
        try RealmToRealmCopyTool.CopySpeakerSetting(from:db,to:target,progress:{_ in})
        XCTAssertEqual(target.object(ofType:RealmSpeakerSetting.self,forPrimaryKey:id)?.displayName,"別の名前")
        XCTAssertTrue(target.object(ofType:RealmSpeakerSetting.self,forPrimaryKey:other.name)?.isDeleted == true)
    }
    func testDisplayNameNewAndLegacyBackupRestorePreservesIDsAndDefault() throws {
        let db=try Realm(configuration:.init(inMemoryIdentifier:UUID().uuidString,schemaVersion:RealmUtil.currentSchemaVersion))
        try NovelSpeakerUtility.repairRequiredSettings(realm:db)
        let standard=try XCTUnwrap(RealmGlobalState.GetInstanceWith(realm:db)?.defaultSpeakerWith(realm:db))
        let standardID=standard.name,id=UUID().uuidString
        let rows:[[String:Any]]=[
            ["name":"old-standard","displayName":"改名した標準","type":"AVSpeechSynthesizer","voiceIdentifier":"fixture-standard","locale":"ja-JP"],
            ["name":id,"displayName":"UUIDの表示名","type":"AVSpeechSynthesizer","voiceIdentifier":"fixture-voice","locale":"ja-JP"],
            ["name":"従来の名前","type":"AVSpeechSynthesizer","voiceIdentifier":"fixture-legacy","locale":"ja-JP"]]
        try RealmUtil.withTemporaryRealmForTesting(configuration:db.configuration) {
            NovelSpeakerUtility.RestoreSpeakerSettings_V_2_0_0(speakerArray:rows as NSArray,defaultSpeakerSettingID:"old-standard",progressUpdate:{_ in})
        }
        XCTAssertEqual(standard.name,standardID);XCTAssertEqual(standard.displayTitle,"改名した標準")
        XCTAssertEqual(db.object(ofType:RealmSpeakerSetting.self,forPrimaryKey:id)?.displayTitle,"UUIDの表示名")
        XCTAssertEqual(db.object(ofType:RealmSpeakerSetting.self,forPrimaryKey:"従来の名前")?.displayTitle,"従来の名前")
        XCTAssertNil(db.object(ofType:RealmSpeakerSetting.self,forPrimaryKey:"old-standard"))
        var legacy=rows[1];legacy.removeValue(forKey:"displayName")
        try RealmUtil.withTemporaryRealmForTesting(configuration:db.configuration) {
            NovelSpeakerUtility.RestoreSpeakerSettings_V_2_0_0(speakerArray:[legacy] as NSArray,defaultSpeakerSettingID:"old-standard",progressUpdate:{_ in})
        }
        XCTAssertEqual(db.object(ofType:RealmSpeakerSetting.self,forPrimaryKey:id)?.displayTitle,"UUIDの表示名")
    }
    func testSpeakerSummarySearchAndJapaneseNumericStableOrdering() {
        func summary(id: String, name: String, engine: String, voice: String, people: [String]) -> SpeakerSettingsSummary {
            let setting = RealmSpeakerSetting()
            setting.name = id
            setting.displayName = name
            return SpeakerSettingsSummary(setting: setting, standardID: "standard", engine: engine, voice: voice, people: people)
        }
        let values=[
            summary(id:"10",name:"話者10",engine:"Irodori-TTS",voice:"明るい声",people:["ひかり"]),
            summary(id:"2",name:"話者2",engine:"VOICEVOX",voice:"こはる - ノーマル",people:[]),
            summary(id:"standard",name:"最後の名前",engine:"システムの音声",voice:"未設定",people:[]),
            summary(id:"b",name:"同じ名前",engine:"Irodori-TTS",voice:"同じ声",people:[]),
            summary(id:"a",name:"同じ名前",engine:"Irodori-TTS",voice:"同じ声",people:[])]
        let sorted=values.sorted {SpeakerSettingsSummary.precedes($0,$1,standardID:"standard")}
        XCTAssertEqual(sorted.first?.id,"standard")
        XCTAssertLessThan(try! XCTUnwrap(sorted.firstIndex(where:{$0.id == "2"})),try! XCTUnwrap(sorted.firstIndex(where:{$0.id == "10"})))
        XCTAssertLessThan(try! XCTUnwrap(sorted.firstIndex(where:{$0.id == "a"})),try! XCTUnwrap(sorted.firstIndex(where:{$0.id == "b"})))
        XCTAssertTrue(values[0].matches(["ひかり"]));XCTAssertTrue(values[1].matches(["こはる"]))
        XCTAssertTrue(values[2].matches(["未設定"]));XCTAssertTrue(values[0].matches([]))
        XCTAssertEqual(SpeakerSettingsSummary.fold("ＶＯＩＣＥＶＯＸ"),SpeakerSettingsSummary.fold("voicevox"))
        XCTAssertFalse(values[0].matches(["不存在"]))
    }
    @MainActor func testRecipeCandidateSnapshotSurvivesUIAndModelChangesBeforeRegistration() async throws {
        let recipe = IrodoriVoiceGenerationRecipe(version: 1, caption: "captured", text: "generated", nativeTexts: ["generated"], seed: 42, steps: 4,
            effectiveFloatOptions: ["speed": 1], modelSHA256: String(repeating: "c", count: 64), modelBytes: 1234,
            runtimeVersion: "0.11.0", speechCommit: IrodoriModelCatalog.speechCommit, chunkPolicy: IrodoriTextChunker.policyVersion)
        let backend = Backend(); await backend.setRecipe(recipe)
        let fixture = try Fixture(backend: backend); defer { fixture.cleanup() }
        let model = fixture.viewModel; model.activate(); try await wait { model.capabilities != nil }
        model.caption = "captured"; model.sampleText = "generated"; model.seed = "42"
        model.prepare(); try await wait { !model.busy }
        XCTAssertEqual(model.candidate?.generationRecipe, recipe)
        model.caption = "edited later"; model.sampleText = "different"; model.seed = "99"
        IrodoriConfiguration(model: "different-after-generation.gguf", instructions: "changed").save()
        model.name = "Snapshot fixture"; model.adopt(); try await wait { !model.busy }
        fixture.realm.refresh()
        let id = try XCTUnwrap(model.lastRegisteredID)
        let row = try XCTUnwrap(fixture.realm.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: id))
        XCTAssertEqual(try IrodoriVoiceAssetStore.record(row).compatibility.generationRecipe, recipe)
        XCTAssertEqual(fixture.realm.objects(RealmSpeakerSetting.self).first?.voiceIdentifier, "irodori")
    }

    @MainActor func testOrdinaryZIPIsRejectedWithoutLosingDraftOrChangingSelection() async throws {
        let fixture = try Fixture(backend: Backend()); defer { fixture.cleanup() }
        let model = fixture.viewModel; model.activate(); try await wait { model.capabilities != nil }
        model.caption = "keep this draft"; model.prepare(); try await wait { !model.busy }
        let candidate = try XCTUnwrap(model.candidate)
        let old = fixture.root.appendingPathComponent("unrelated.zip"); try Data("not archive".utf8).write(to: old)
        model.inspectMedia(source: old)
        XCTAssertFalse(model.busy); XCTAssertEqual(model.candidate?.directory, candidate.directory)
        XCTAssertTrue(model.status.contains(".novelspeaker-voice+zip"))
        model.importSharedVoice(old)
        XCTAssertFalse(model.busy); XCTAssertEqual(model.candidate?.directory, candidate.directory)
        XCTAssertTrue(fixture.realm.objects(RealmIrodoriVoiceAsset.self).isEmpty)
        XCTAssertEqual(fixture.realm.objects(RealmSpeakerSetting.self).first?.voiceIdentifier, "irodori")
    }

    @MainActor func testGenerateAuditionAdoptRenameKeepsFrozenVoiceAndUUID() async throws {
        let backend = Backend()
        let fixture = try Fixture(backend: backend); defer { fixture.cleanup() }
        let model = fixture.viewModel; model.activate()
        try await wait { model.capabilities != nil }
        let config = IrodoriConfiguration.current
        model.caption = "生成専用Caption"; model.prepare()
        try await wait { !model.busy }
        XCTAssertNotNil(model.candidate)
        let sent = await backend.generation()
        XCTAssertEqual(sent?.caption, "生成専用Caption"); XCTAssertEqual(sent?.seed, 1); XCTAssertEqual(sent?.steps, 4)
        XCTAssertEqual(fixture.realm.objects(RealmIrodoriVoiceAsset.self).count, 0)
        XCTAssertEqual(fixture.realm.objects(RealmSpeakerSetting.self).first?.voiceIdentifier, "irodori")
        model.audition(); try await wait { !model.busy }; model.stopAudio()
        model.name = "採用した声"; model.adopt(); try await wait { !model.busy }
        fixture.realm.refresh()
        XCTAssertEqual(fixture.realm.objects(RealmSpeakerSetting.self).first?.voiceIdentifier, "irodori")
        let id = try XCTUnwrap(model.lastRegisteredID)
        XCTAssertNotEqual(id, "irodori"); XCTAssertNotNil(UUID(uuidString: id)); XCTAssertNil(model.candidate)
        let voice = try XCTUnwrap(fixture.realm.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: id))
        let hash = voice.contentSHA256
        model.rename(id: id, to: "名前だけ変更")
        fixture.realm.refresh()
        XCTAssertEqual(voice.id, id); XCTAssertEqual(voice.contentSHA256, hash); XCTAssertEqual(voice.displayName, "名前だけ変更")
        XCTAssertEqual(try fixture.store.resolve(voiceIdentifier: id).voiceSHA256, hash)
        XCTAssertEqual(IrodoriConfiguration.current.instructions, config.instructions)
        XCTAssertEqual(IrodoriConfiguration.current.reference, config.reference)
    }
    @MainActor func testRangePauseResumeUsesOriginalOffsetAndBoundaryValidation() async throws {
        let fixture = try Fixture(backend: Backend()); defer { fixture.cleanup() }
        let model = fixture.viewModel; model.activate()
        let source = fixture.root.appendingPathComponent("range.wav")
        try IrodoriRuntime.referenceWav([Float](repeating:0.1,count:192000),rate:48000).write(to:source)
        model.inspectMedia(source:source); try await wait { !model.busy }
        model.mediaStart = 1; model.mediaEnd = 3
        model.previewMedia(); try await wait { !model.busy }
        try await Task.sleep(nanoseconds:100_000_000)
        model.pauseOrResumeMedia()
        let position = try XCTUnwrap(model.mediaPosition)
        XCTAssertTrue(model.mediaPaused); XCTAssertFalse(model.playing)
        XCTAssertGreaterThan(position,1); XCTAssertLessThan(position,3)
        try await Task.sleep(nanoseconds:80_000_000); model.updateMediaPosition()
        XCTAssertEqual(try XCTUnwrap(model.mediaPosition),position,accuracy:0.005)
        model.pauseOrResumeMedia(); XCTAssertTrue(model.playing)
        model.pauseOrResumeMedia(); model.setMediaBoundary(start:true)
        XCTAssertGreaterThan(model.mediaStart,1); XCTAssertLessThan(model.mediaStart,3)
        XCTAssertFalse(model.playing); XCTAssertFalse(model.mediaPaused)
        let savedStart = model.mediaStart
        model.setMediaBoundary(start:false) // Equal boundaries must be rejected.
        XCTAssertEqual(model.mediaEnd,3); XCTAssertEqual(model.mediaStart,savedStart)
        model.previewMedia(); try await wait { !model.busy }; model.pauseOrResumeMedia()
        model.setMediaBoundary(start:false)
        XCTAssertGreaterThan(model.mediaEnd,model.mediaStart)
        model.cancel(); XCTAssertNil(model.media); XCTAssertNil(model.mediaPosition)
        XCTAssertEqual(fixture.realm.objects(RealmSpeakerSetting.self).first?.voiceIdentifier,"irodori")
    }
    @MainActor func testRangeEndRepeatedPreviewAndEditedBoundaryCannotResumeStaleRange() async throws {
        let fixture = try Fixture(backend:Backend()); defer { fixture.cleanup() }
        let model=fixture.viewModel
        let wav=fixture.root.appendingPathComponent("terminal.wav")
        try IrodoriRuntime.referenceWav([Float](repeating:0.1,count:96000),rate:48000).write(to:wav)
        model.inspectMedia(source:wav);try await wait {!model.busy}
        model.mediaStart=1.5;model.mediaEnd=2
        model.previewMedia();try await wait {!model.busy}
        try await wait {!model.playing}
        XCTAssertEqual(try XCTUnwrap(model.mediaPosition),2,accuracy:0.001)
        model.setMediaBoundary(start:true);XCTAssertEqual(model.mediaStart,1.5)
        model.setMediaBoundary(start:false);XCTAssertEqual(model.mediaEnd,2)
        model.previewMedia();try await wait {!model.busy}
        model.pauseOrResumeMedia();model.mediaEnd=1.9;model.mediaRangeEdited()
        XCTAssertFalse(model.mediaPaused);XCTAssertFalse(model.playing)
        model.pauseOrResumeMedia();XCTAssertFalse(model.playing)
        model.mediaStart = -1; model.previewMedia();XCTAssertFalse(model.busy)
        model.mediaStart = 0; model.mediaEnd = 3;model.previewMedia();XCTAssertFalse(model.busy)
        model.cancel();XCTAssertNil(model.mediaPosition)
    }
    @MainActor func testCandidateSourceAuditionPlaysStoredBytesWithoutRegenerating() async throws {
        let backend = Backend(); let fixture = try Fixture(backend:backend); defer { fixture.cleanup() }
        let model = fixture.viewModel; model.activate(); try await wait { model.capabilities != nil }
        model.prepare(); try await wait { !model.busy }
        let file = try XCTUnwrap(model.candidate?.audition)
        let hash = IrodoriVoiceAssetStore.digest(try Data(contentsOf:file))
        model.sampleText = "別の本文に変更しても元音声は変わりません。"
        model.auditionSource(); XCTAssertEqual(model.lastPlaybackSHA256,hash); XCTAssertTrue(model.playing)
        model.stopAudio(); model.auditionSource(); XCTAssertEqual(model.lastPlaybackSHA256,hash)
        let count = await backend.count(); XCTAssertEqual(count,1)
    }
    @MainActor func testDoubleTapAndCancelCannotAdoptOrPublishLateCandidate() async throws {
        let backend = Backend(delay: 500_000_000)
        let fixture = try Fixture(backend: backend); defer { fixture.cleanup() }
        let model = fixture.viewModel; model.activate(); try await wait { model.capabilities != nil }
        model.prepare(); model.prepare()
        try await Task.sleep(nanoseconds: 30_000_000)
        model.cancel(); try await wait { !model.busy }
        let count = await backend.count(); XCTAssertEqual(count, 1)
        XCTAssertNil(model.candidate); XCTAssertFalse(model.playing)
        fixture.realm.refresh(); XCTAssertTrue(fixture.realm.objects(RealmIrodoriVoiceAsset.self).isEmpty)
        XCTAssertEqual(fixture.realm.objects(RealmSpeakerSetting.self).first?.voiceIdentifier, "irodori")
    }
    @MainActor func testLeavingDuringGenerationAndAuditionNeverPlaysOrAdopts() async throws {
        let fixture = try Fixture(backend: Backend(delay: 300_000_000)); defer { fixture.cleanup() }
        let model = fixture.viewModel; model.activate(); try await wait { model.capabilities != nil }
        model.prepare(); model.close(); try await wait { !model.busy }
        XCTAssertNil(model.candidate); XCTAssertFalse(model.playing)
        model.activate(); try await wait { model.capabilities != nil }
        model.prepare(); try await wait { !model.busy }
        XCTAssertNotNil(model.candidate)
        model.audition(); model.close(); try await wait { !model.busy }
        XCTAssertFalse(model.playing); XCTAssertNil(model.candidate)
        XCTAssertTrue(fixture.realm.objects(RealmIrodoriVoiceAsset.self).isEmpty)
    }
    @MainActor func testFailedAdoptionLeavesOldReferenceAndNoOrphanRecord() async throws {
        let fixture = try Fixture(backend: Backend()); defer { fixture.cleanup() }
        let model = fixture.viewModel; model.activate(); try await wait { model.capabilities != nil }
        model.prepare(); try await wait { !model.busy }
        let speaker = try XCTUnwrap(fixture.realm.objects(RealmSpeakerSetting.self).first)
        try Data("invalid voice".utf8).write(to: try XCTUnwrap(model.candidate?.voice))
        model.adopt(); try await wait { !model.busy }; fixture.realm.refresh()
        XCTAssertEqual(speaker.voiceIdentifier, "irodori"); XCTAssertTrue(fixture.realm.objects(RealmIrodoriVoiceAsset.self).isEmpty)
        XCTAssertNotNil(model.candidate)
    }
    @MainActor func testAdoptedUIVoiceResolvesThroughManualPersonAndDialogue() async throws {
        let fixture = try Fixture(backend: Backend()); defer { fixture.cleanup() }
        let model = fixture.viewModel; model.activate(); try await wait { model.capabilities != nil }
        model.prepare(); try await wait { !model.busy }; model.adopt(); try await wait { !model.busy }
        fixture.realm.refresh()
        let registered = try XCTUnwrap(model.rows.first { $0.id == model.lastRegisteredID }); model.choose(registered)
        let id = try XCTUnwrap(fixture.realm.objects(RealmSpeakerSetting.self).first?.voiceIdentifier)
        let text = "「はい。」"; let person = RealmManualDialoguePerson(); person.novelID = "synthetic"; person.speakerID = "fixture"
        var assignment=ManualDialogueAssignment(); assignment.novelID = person.novelID; assignment.chapterNumber = 1
        assignment.kind = "person"; assignment.personID = person.id; assignment.contentHash = ManualDialogueDetector.hash(text)
        assignment.location = 0; assignment.length = (text as NSString).length
        try fixture.realm.write { fixture.realm.add(person); try FixtureDialogue.insert(assignment,in:fixture.realm) }
        let settings = ManualDialogueSettings.load(realm: fixture.realm, novelID: person.novelID, cache: StoryTextClassifier.SpeakerSettingCache())
        let snapshot = settings.prepare(content: text, page: 1, sections: [], fallback: SpeakerSetting(voiceIdentifier: "narrator"))
        let blocks = StoryTextClassifier.CategorizeStoryText(content: text, withMoreSplitTargets: [], moreSplitMinimumLetterCount: 3, defaultSpeaker: SpeakerSetting(voiceIdentifier: "narrator"), sectionConfigList: [], waitConfigList: [], indexedSpeechModArray: [:], manualSnapshot: snapshot)
        let block = try XCTUnwrap(blocks.first)
        XCTAssertEqual(block.type, "IRODORI"); XCTAssertEqual(block.voiceIdentifier, id)
        let resolved = try fixture.store.resolve(voiceIdentifier: block.voiceIdentifier)
        XCTAssertNotNil(resolved.voice); XCTAssertEqual(resolved.voiceSHA256, fixture.realm.objects(RealmIrodoriVoiceAsset.self).first?.contentSHA256)
    }
    func testExistingModelCapabilitiesInspectMetadataWithoutLoadingWeights() async throws {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("IrodoriNativeTestModel.gguf")
        guard FileManager.default.fileExists(atPath: source.path) else { throw XCTSkip("Existing permitted model fixture not provided") }
        let before = await IrodoriRuntime.shared.modelSnapshot()
        try IrodoriVoiceCapabilities.validateMainModel(source)
        let caps = try IrodoriVoiceCapabilities.inspect(model: source)
        XCTAssertTrue(caps.caption); XCTAssertTrue(caps.seed); XCTAssertTrue(caps.steps); XCTAssertTrue(caps.withoutReference)
        XCTAssertNil(caps.captionWeight, "The permitted fixture is MeanFlow; guidance is fixed")
        XCTAssertEqual(caps.defaultSteps,4)
        XCTAssertEqual(caps.speed?.initial,1)
        XCTAssertEqual(caps.speed?.minimum,0.25)
        XCTAssertEqual(caps.speed?.maximum,4)
        let after = await IrodoriRuntime.shared.modelSnapshot()
        XCTAssertEqual(before.loads, after.loads); XCTAssertEqual(before.loaded, after.loaded)
    }
    @MainActor func testGGUFFileImportChecksCompatibilityBeforePublishingAnyAsset() async throws {
        let fixture = try Fixture(backend: IrodoriNativeVoicePreparer(testingCPU: true)); defer { fixture.cleanup() }
        let before = await IrodoriRuntime.shared.modelSnapshot()
        let source = fixture.root.appendingPathComponent("import.voice.gguf")
        let data = IrodoriVoiceRegistrationUITestFixture.gguf(voice: true)
        try data.write(to: source)
        XCTAssertThrowsError(try IrodoriVoiceCapabilities.validateMainModel(source))
        let model = fixture.viewModel
        model.prepare(source: source); try await wait { !model.busy }
        let candidate = try XCTUnwrap(model.candidate, model.status)
        XCTAssertEqual(try Data(contentsOf: candidate.voice), data)
        XCTAssertNil(candidate.originalPackage); XCTAssertTrue(fixture.realm.objects(RealmIrodoriVoiceAsset.self).isEmpty)
        model.cancel()
        try IrodoriVoiceRegistrationUITestFixture.gguf(voice: true, codec: String(repeating: "b", count: 64)).write(to: source)
        model.prepare(source: source); try await wait { !model.busy }
        XCTAssertNil(model.candidate); XCTAssertEqual(model.libraryError, IrodoriAssetFailure(code: "incompatible").localizedDescription)
        XCTAssertEqual(fixture.realm.objects(RealmSpeakerSetting.self).first?.voiceIdentifier, "irodori")
        let after = await IrodoriRuntime.shared.modelSnapshot(); XCTAssertEqual(before.loads, after.loads)
    }
    func testGenerationValidationAndUnconfiguredCatalogDoNotInventOptionsOrURL() throws {
        XCTAssertNil(try IrodoriVoiceCatalogConfiguration().endpoint)
        XCTAssertThrowsError(try IrodoriVoiceCatalogConfiguration(endpoint: URL(string: "http://example.invalid/catalog.json")))
        var options = IrodoriVoiceGenerationParameters()
        options.seed = -1; XCTAssertThrowsError(try options.validate())
        options.seed = 1; options.steps = 0; XCTAssertThrowsError(try options.validate())
        options.steps = 4; options.text = ""; XCTAssertThrowsError(try options.validate())
        options.text = "はい。"; XCTAssertNoThrow(try options.validate())
        let wav = try IrodoriRuntime.referenceWav([0, 0.1, -0.1], rate: 48000)
        XCTAssertEqual(wav[20], 3); XCTAssertEqual(wav[34], 32); XCTAssertEqual(wav.count, 56)
        XCTAssertThrowsError(try IrodoriRuntime.referenceWav([.nan], rate: 48000))
    }
    @MainActor func testLateAudioCompletionCannotChangeNewerStatus() async throws {
        let fixture = try Fixture(backend: Backend()); defer { fixture.cleanup() }
        let model = fixture.viewModel; model.status = "新しい処理中"
        let stale = try AVAudioPlayer(data: IrodoriRuntime.wav([Float](repeating: 0.1, count: 2400), rate: 24000))
        model.audioPlayerDidFinishPlaying(stale, successfully: true)
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(model.status, "新しい処理中")
    }
    func testLanguageEngineRegistryUsesLanguageAndAvailability() {
        let installed: Set<String> = ["ja-JP", "en-US"]
        XCTAssertEqual(SpeechLanguageEngineCatalog.engines(language: "ja-JP", systemLanguages: installed, voicevox: true, irodori: true), [.avSpeechSynthesizer,.voicevox,.irodori])
        XCTAssertEqual(SpeechLanguageEngineCatalog.engines(language: "en-US", systemLanguages: installed, voicevox: true, irodori: true), [.avSpeechSynthesizer])
        XCTAssertEqual(SpeechLanguageEngineCatalog.engines(language: "ja-JP", systemLanguages: installed, voicevox: false, irodori: false), [.avSpeechSynthesizer])
        XCTAssertFalse(IrodoriConfiguration.isRegistrationUITesting)
    }
    @MainActor func testGenerationStepsFollowSelectedModelWithoutLeakingAcrossModels() async throws {
        let old = IrodoriVoiceCapabilities(defaultSteps: 4, caption: true, seed: true, steps: true, withoutReference: true)
        let mf = IrodoriVoiceCapabilities(defaultSteps: 4, requiresDifferentModelForVoiceDesign: true, caption: false, seed: true, steps: false, withoutReference: false)
        let q4 = IrodoriVoiceCapabilities(defaultSteps: 10, caption: true, seed: true, steps: true, withoutReference: true)
        let backend = Backend(options: old)
        let fixture = try Fixture(backend: backend); defer { fixture.cleanup() }
        let model = fixture.viewModel
        func select(_ name: String, _ caps: IrodoriVoiceCapabilities) async throws {
            model.rememberGenerationInputs()
            var config = IrodoriConfiguration.current
            config.model = fixture.model.lastPathComponent + "-" + name
            config.save()
            await backend.setOptions(caps)
            model.activate(restoringGenerationInputs: true)
            try await wait { model.generationModelID == config.model }
        }
        model.activate(restoringGenerationInputs: true)
        try await wait { model.capabilities != nil }
        model.steps = 4
        try await select("mf", mf)
        try await select("q4", q4)
        XCTAssertEqual(model.steps, 10)
        model.steps = 14
        try await select("other-q4", q4)
        XCTAssertEqual(model.steps, 10)
        model.steps = 12
        try await select("q4", q4)
        XCTAssertEqual(model.steps, 14)
        try await select("other-q4", q4)
        XCTAssertEqual(model.steps, 12)
    }
    @MainActor func testSupportedGenerationOptionsDefaultsSeedAndSearch() async throws {
        let caps = IrodoriVoiceCapabilities(speed: .init(initial:1, minimum:0.25, maximum:4), captionWeight: .init(initial:3, minimum:0, maximum:10), defaultSteps:40, caption:true, seed:true, steps:true, withoutReference:true)
        let backend = Backend(options: caps)
        let fixture = try Fixture(backend: backend); defer { fixture.cleanup() }
        let model = fixture.viewModel; model.activate(); try await wait { model.capabilities != nil }
        XCTAssertEqual(model.steps, 40); XCTAssertEqual(model.generationSpeed, 1); XCTAssertEqual(model.captionWeight, 3)
        model.seed = "0"; model.adjustSeed(-1); XCTAssertEqual(model.seed,"0")
        model.adjustSeed(1); XCTAssertEqual(model.seed,"1")
        model.seed = "9007199254740991"; model.adjustSeed(1); XCTAssertEqual(model.seed,"9007199254740991")
        model.generationSpeed = 1.25; model.captionWeight = 4; model.prepare(); try await wait { !model.busy }
        let options = await backend.generation(); XCTAssertEqual(options?.speed,1.0,"Hidden earlier speed input must not affect normal creation"); XCTAssertEqual(options?.captionWeight,4)
        model.resetGenerationDefaults(); XCTAssertEqual(model.steps,40); XCTAssertEqual(model.captionWeight,3); XCTAssertEqual(model.generationSpeed,1)
        model.rows = [.init(id:"a",name:"明るい声",state:.ready),.init(id:"b",name:"静かな声",state:.missing)]
        XCTAssertEqual(model.filteredVoices("明るい").map(\.id),["a"])
        XCTAssertEqual(model.filteredVoices("存在しない").count,0)
    }
    @MainActor func testMediaInspectionRangePreviewPreparationAndCancellation() async throws {
        let fixture = try Fixture(backend: Backend()); defer { fixture.cleanup() }
        let source = fixture.root.appendingPathComponent("名前の候補.wav")
        try IrodoriRuntime.referenceWav([Float](repeating:0.1,count:48000),rate:48000).write(to:source)
        let model = fixture.viewModel; model.inspectMedia(source:source); try await wait { !model.busy }
        XCTAssertNotNil(model.media); XCTAssertEqual(model.name,"名前の候補")
        XCTAssertEqual(fixture.realm.objects(RealmSpeakerSetting.self).first?.voiceIdentifier,"irodori")
        model.mediaStart = 0.2; model.mediaEnd = 0.7; model.previewMedia(); try await wait { !model.busy }; model.stopAudio()
        XCTAssertTrue(model.status.contains("試聴"),model.status)
        model.prepareMedia(); try await wait { !model.busy }
        XCTAssertNotNil(model.candidate); XCTAssertNil(model.media); XCTAssertEqual(model.name,"名前の候補")
        model.cancel(); XCTAssertNil(model.candidate)
        XCTAssertEqual(IrodoriMediaImporter.proposedName(URL(fileURLWithPath:"/synthetic/自作.voice.gguf")),"自作")
        model.inspectMedia(source:source); try await wait { !model.busy }
        let privateFolder = try XCTUnwrap(model.media?.directory); model.cancel()
        XCTAssertFalse(FileManager.default.fileExists(atPath:privateFolder.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath:source.path))
        XCTAssertThrowsError(try IrodoriMediaImporter.validate(start:2,end:1,duration:5))
        XCTAssertThrowsError(try IrodoriMediaImporter.validate(start:0,end:121,duration:200))
        XCTAssertThrowsError(try IrodoriMediaImporter.validate(start:.nan,end:1,duration:5))
    }

    func testCompressedAudioAndVideoContainerRangeUseNoNativeModel() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("media-test-" + UUID().uuidString)
        try fm.createDirectory(at:root,withIntermediateDirectories:false); defer { try? fm.removeItem(at:root) }
        let audio = root.appendingPathComponent("短い音声.m4a")
        func writeAAC() throws {
            let output = try AVAudioFile(forWriting:audio,settings:[AVFormatIDKey:kAudioFormatMPEG4AAC,AVSampleRateKey:48000,AVNumberOfChannelsKey:1,AVEncoderBitRateKey:64000])
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat:output.processingFormat,frameCapacity:96000)); buffer.frameLength=96000
            let pcm = try XCTUnwrap(buffer.floatChannelData?[0])
            for i in 0..<96000 { pcm[i]=Float(sin(Double(i)*440*2*Double.pi/48000)*0.1) }
            try output.write(from:buffer)
        }
        try writeAAC()
        let asset=AVURLAsset(url:audio)
        let tracks=try await asset.loadTracks(withMediaType:.audio)
        let track=try XCTUnwrap(tracks.first)
        let descriptions=try await track.load(.formatDescriptions)
        let movie=root.appendingPathComponent("音声付き動画.mov")
        let writer=try AVAssetWriter(outputURL:movie,fileType:.mov)
        let audioInput=AVAssetWriterInput(mediaType:.audio,outputSettings:nil,sourceFormatHint:descriptions.first)
        let videoInput=AVAssetWriterInput(mediaType:.video,outputSettings:[AVVideoCodecKey:AVVideoCodecType.h264,AVVideoWidthKey:16,AVVideoHeightKey:16])
        let adaptor=AVAssetWriterInputPixelBufferAdaptor(assetWriterInput:videoInput,sourcePixelBufferAttributes:[kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32ARGB,kCVPixelBufferWidthKey as String:16,kCVPixelBufferHeightKey as String:16])
        writer.add(audioInput); writer.add(videoInput)
        XCTAssertTrue(writer.startWriting()); writer.startSession(atSourceTime:.zero)
        var pixel: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault,16,16,kCVPixelFormatType_32ARGB,nil,&pixel),kCVReturnSuccess)
        let buffer=try XCTUnwrap(pixel)
        CVPixelBufferLockBaseAddress(buffer,[])
        CVPixelBufferGetBaseAddress(buffer)?.initializeMemory(as:UInt8.self,repeating:0,count:CVPixelBufferGetBytesPerRow(buffer)*16)
        CVPixelBufferUnlockBaseAddress(buffer,[])
        for seconds in [0.0,2.0] {
            for _ in 0..<1000 { if videoInput.isReadyForMoreMediaData { break }; try await Task.sleep(nanoseconds:1_000_000) }
            XCTAssertTrue(adaptor.append(buffer,withPresentationTime:CMTime(seconds:seconds,preferredTimescale:48000)))
        }
        videoInput.markAsFinished()
        let reader=try AVAssetReader(asset:asset)
        let output=AVAssetReaderTrackOutput(track:track,outputSettings:nil); reader.add(output); XCTAssertTrue(reader.startReading())
        while let sample=output.copyNextSampleBuffer() {
            for _ in 0..<1000 { if audioInput.isReadyForMoreMediaData { break }; try await Task.sleep(nanoseconds:1_000_000) }
            XCTAssertTrue(audioInput.append(sample))
        }
        audioInput.markAsFinished(); await writer.finishWriting()
        XCTAssertEqual(writer.status,.completed,writer.error?.localizedDescription ?? "")
        let before=await IrodoriRuntime.shared.modelSnapshot()
        for source in [audio,movie] {
            let input=try await IrodoriMediaImporter.inspect(source:source)
            defer { try? fm.removeItem(at:input.directory) }
            XCTAssertGreaterThan(input.duration,1.9)
            let selected=root.appendingPathComponent(UUID().uuidString + ".wav")
            try IrodoriMediaImporter.extract(input,start:0.5,end:1,destination:selected)
            XCTAssertEqual(try IrodoriReferenceAudioStore.waveDuration(selected),0.5,accuracy:0.03)
            let package=root.appendingPathComponent(UUID().uuidString)
            let saved=try IrodoriReferenceAudioStore.importAudio(source:selected,destination:package)
            XCTAssertEqual(saved.inputFormat.bits,32); XCTAssertTrue(saved.inputFormat.floatingPoint)
            let check=root.appendingPathComponent(UUID().uuidString + ".wav")
            let restored=try IrodoriReferenceAudioStore.materialize(package:package,destination:check)
            XCTAssertEqual(saved.pcmSHA256,restored.pcmSHA256)
        }
        let after=await IrodoriRuntime.shared.modelSnapshot(); XCTAssertEqual(before.loads,after.loads)
    }

}
#endif

#if targetEnvironment(simulator)
final class IrodoriVoiceRegistrationNativeTest: XCTestCase {
    @MainActor private func wait(_ condition: @escaping () -> Bool) async throws {
        for _ in 0..<12000 { if condition() { return }; try await Task.sleep(nanoseconds: 10_000_000) }
        XCTFail("Native preparation did not settle")
    }
    private func assertAudio(_ data: Data) throws {
        XCTAssertEqual(data.prefix(4), Data("RIFF".utf8)); XCTAssertGreaterThan(data.count, 44)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        try data.write(to: url); defer { try? FileManager.default.removeItem(at: url) }
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let samples = try XCTUnwrap(buffer.floatChannelData?[0])
        let peak = UnsafeBufferPointer(start: samples, count: Int(buffer.frameLength)).reduce(Float(0)) { max($0, abs($1)) }
        XCTAssertGreaterThan(peak, 0.0001)
    }
    @MainActor func testRealCaptionGenerateEncodeAdoptManualResolveReferenceSwitchAndCancel() async throws {
        guard IrodoriRuntime.supportsCPUTest else { throw XCTSkip("Requires DEBUG simulator app") }
        let temp = FileManager.default.temporaryDirectory
        let modelSource = temp.appendingPathComponent("IrodoriNativeTestModel.gguf")
        let reference = temp.appendingPathComponent("ReferenceFloat32Fixture.wav")
        guard FileManager.default.fileExists(atPath: modelSource.path), FileManager.default.fileExists(atPath: reference.path) else { throw XCTSkip("Provide existing permitted model/reference in dedicated simulator; no download") }
        let root = temp.appendingPathComponent("NativeRegistration-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: IrodoriConfiguration.directory, withIntermediateDirectories: true)
        let link = IrodoriConfiguration.directory.appendingPathComponent("native-registration-" + UUID().uuidString + ".gguf")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: modelSource)
        let previous = UserDefaults.standard.object(forKey: "IrodoriConfiguration")
        let realm = try Realm(configuration: .init(inMemoryIdentifier: UUID().uuidString, objectTypes: [RealmSpeakerSetting.self, RealmIrodoriVoiceAsset.self, CreamAsset.self, RealmManualDialoguePerson.self, RealmManualDialogueChapterAssignments.self, RealmGlobalState.self, RealmNovel.self]))
        let speaker = RealmSpeakerSetting(); speaker.name = "native-registration-fixture"; speaker.type = "IRODORI"; speaker.voiceIdentifier = "irodori"
        try realm.write { realm.add(speaker) }
        let store = IrodoriVoiceAssetStore.shared; store.refresh(realm: realm)
        let config = realm.configuration
        let backend = IrodoriNativeVoicePreparer(testingCPU: true)
        let model = IrodoriVoiceRegistrationModel(speakerID: speaker.name, backend: backend, realmProvider: { try Realm(configuration: config) })
        defer {
            model.close(); realm.refresh()
            for row in realm.objects(RealmIrodoriVoiceAsset.self) {
                if let url = row.voiceFile?.filePath { try? FileManager.default.removeItem(at: url) }
                try? FileManager.default.removeItem(at: store.originalsDirectory.appendingPathComponent(row.id))
            }
            try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: link)
            if let previous { UserDefaults.standard.set(previous, forKey: "IrodoriConfiguration") } else { UserDefaults.standard.removeObject(forKey: "IrodoriConfiguration") }
        }
        IrodoriConfiguration(model: link.lastPathComponent).save()
        let core = VoicevoxCore.shared
        do {
            let caps = try await backend.capabilities()
            XCTAssertTrue(caps.caption); XCTAssertTrue(caps.withoutReference); XCTAssertTrue(caps.seed); XCTAssertTrue(caps.steps)
            let beforeInspection = await IrodoriRuntime.shared.modelSnapshot(); XCTAssertFalse(beforeInspection.loaded)
            try await core.setUp(dictDirectoryPath: XCTUnwrap(Bundle.main.path(forResource: "open_jtalk_dic_utf_8-1.11", ofType: nil)), voiceModelFilePaths: [VoicevoxTestVoiceModel.requirePath()])
            try await core.resumeAfterEngineSwitch()
            let styles = await core.styles
            let style = try XCTUnwrap(styles.first?.styleId)
            try assertAudio(await core.synthesizeBlock(text: "あ。", styleId: style))
            model.activate(); try await wait { model.capabilities != nil }
            model.caption = "落ち着いた明るく自然な声。"; model.sampleText = "はい。"; model.steps = 4; model.seed = "1"
            model.prepare(); try await wait { !model.busy }
            XCTAssertNotNil(model.candidate, model.status)
            let afterGeneration = await IrodoriRuntime.shared.modelSnapshot()
            XCTAssertTrue(afterGeneration.loaded); XCTAssertEqual(afterGeneration.loads, beforeInspection.loads + 1)
            let voAfterGeneration = await core.modelLifecycleSnapshot(); XCTAssertEqual(voAfterGeneration.loadedModels, 0)
            let candidate = try XCTUnwrap(model.candidate)
            let recipe = try XCTUnwrap(candidate.generationRecipe)
            XCTAssertEqual(recipe.caption, "落ち着いた明るく自然な声。")
            XCTAssertEqual(recipe.text, "はい。")
            XCTAssertEqual(recipe.seed, 1); XCTAssertEqual(recipe.steps, 4)
            XCTAssertTrue(recipe.isValid)
            XCTAssertEqual(recipe.modelSHA256, try IrodoriVoiceAssetStore.streamHash(link, maximum: 8 * 1024 * 1024 * 1024))
            XCTAssertEqual(try IrodoriGGUF.read(candidate.voice, voice: true).strings["general.architecture"], "irodori-tts-voice")
            model.audition(); try await wait { !model.busy }; model.stopAudio()
            XCTAssertTrue(model.status.contains("試聴"), model.status)
            model.name = "native-fixed-voice"; model.adopt(); try await wait { !model.busy }; try await wait { model.rows.contains { $0.id == model.lastRegisteredID } }; model.choose(try XCTUnwrap(model.rows.first { $0.id == model.lastRegisteredID }))
            realm.refresh(); let id = speaker.voiceIdentifier; XCTAssertNotEqual(id, "irodori"); XCTAssertNotNil(UUID(uuidString: id))
            let person = RealmManualDialoguePerson(); person.novelID = "native-synthetic"; person.speakerID = speaker.name
            let text = "「はい。」"; var assignment=ManualDialogueAssignment(); assignment.novelID = person.novelID; assignment.chapterNumber = 1
            assignment.kind = "person"; assignment.personID = person.id; assignment.contentHash = ManualDialogueDetector.hash(text); assignment.location = 0; assignment.length = (text as NSString).length
            try realm.write { realm.add(person); try FixtureDialogue.insert(assignment,in:realm) }
            let settings = ManualDialogueSettings.load(realm: realm, novelID: person.novelID, cache: StoryTextClassifier.SpeakerSettingCache())
            let snapshot = settings.prepare(content: text, page: 1, sections: [], fallback: SpeakerSetting(voiceIdentifier: "narrator"))
            let blocks = StoryTextClassifier.CategorizeStoryText(content: text, withMoreSplitTargets: [], moreSplitMinimumLetterCount: 3, defaultSpeaker: SpeakerSetting(voiceIdentifier: "narrator"), sectionConfigList: [], waitConfigList: [], indexedSpeechModArray: [:], manualSnapshot: snapshot)
            let block = try XCTUnwrap(blocks.first); XCTAssertEqual(block.voiceIdentifier, id)
            let wav = try await IrodoriRuntime.shared.withCPUForTesting {
                try await core.synthesizeBlock(request: .init(key: VoicevoxDiskCacheStore.key(text: block.speechText, styleId: IrodoriConfiguration.styleID, voiceIdentifier: block.voiceIdentifier), text: block.speechText, styleId: IrodoriConfiguration.styleID, voiceIdentifier: block.voiceIdentifier))
            }
            try assertAudio(wav)
            model.prepare(source: reference); try await wait { !model.busy }; XCTAssertNotNil(model.candidate, model.status)
            model.audition(); try await wait { !model.busy }; model.stopAudio()
            XCTAssertTrue(model.status.contains("試聴"), model.status)
            let afterReference = await IrodoriRuntime.shared.modelSnapshot()
            XCTAssertEqual(afterReference.loads, afterGeneration.loads, "Only the voice changed; the main model must remain loaded")
            XCTAssertEqual(speaker.voiceIdentifier, id)
            model.cancel()
            model.sampleText = "キャンセルの検証です。"
            model.audition(row: .init(id: id, name: "native-fixed-voice", state: .ready))
            try await wait { IrodoriRuntime.shared.hasActiveRequest || !model.busy }
            XCTAssertTrue(IrodoriRuntime.shared.hasActiveRequest)
            model.cancel(); try await wait { !model.busy }
            XCTAssertFalse(model.playing); XCTAssertEqual(speaker.voiceIdentifier, id)
            let cancelled = await IrodoriRuntime.shared.modelSnapshot(); XCTAssertFalse(cancelled.loaded)
            try assertAudio(await core.synthesizeBlock(text: "あ。", styleId: style))
            try await core.suspendForEngineSwitch(); try await core.resumeAfterEngineSwitch()
            let finished = await core.modelLifecycleSnapshot(); XCTAssertEqual(finished.loadedModels, 0)
            let finalIro = await IrodoriRuntime.shared.modelSnapshot(); XCTAssertFalse(finalIro.loaded)
            print("IRODORI_REGISTRATION_NATIVE caption=true generated=true encoded=true manual_resolution=true reference_switch_without_main_reload=true cancellation=true heavy_models_released=true")
        } catch {
            model.cancel()
            try? await core.suspendForEngineSwitch(); await IrodoriRuntime.shared.unloadModel(); try? await core.resumeAfterEngineSwitch()
            throw error
        }
    }
    @MainActor func testReferenceSpeedTransferUsingExistingGeneratedAudio() async throws {
        guard IrodoriRuntime.supportsCPUTest else { throw XCTSkip("DEBUG Simulator CPU only") }
        let fm = FileManager.default, temp = FileManager.default.temporaryDirectory
        let source = temp.appendingPathComponent("IrodoriNativeTestModel.gguf")
        let previousEvidence = temp.appendingPathComponent("NativeParametersEvidence")
        guard fm.fileExists(atPath:source.path), fm.fileExists(atPath:previousEvidence.appendingPathComponent("generation-0.wav").path), fm.fileExists(atPath:previousEvidence.appendingPathComponent("generation-1.wav").path) else { throw XCTSkip("Requires existing permitted model and earlier generated audio") }
        let root = temp.appendingPathComponent("ReferenceSpeedTransferEvidence")
        try fm.createDirectory(at:root,withIntermediateDirectories:true)
        let link = IrodoriConfiguration.directory.appendingPathComponent("speed-transfer-"+UUID().uuidString+".gguf")
        try fm.createSymbolicLink(at:link,withDestinationURL:source)
        let previous = UserDefaults.standard.object(forKey:"IrodoriConfiguration")
        defer {
            try? fm.removeItem(at:link)
            if let previous { UserDefaults.standard.set(previous,forKey:"IrodoriConfiguration") } else { UserDefaults.standard.removeObject(forKey:"IrodoriConfiguration") }
        }
        IrodoriConfiguration(model:link.lastPathComponent).save()
        let backend = IrodoriNativeVoicePreparer(testingCPU:true)
        var cases:[[String:Any]] = []
        do {
            for (index,speed) in [(0,0.75),(1,1.25)] {
                let wav = previousEvidence.appendingPathComponent("generation-\(index).wav")
                let folder = root.appendingPathComponent(UUID().uuidString)
                let prepared = try await backend.prepare(source:wav,generation:nil,directory:folder)
                defer { try? fm.removeItem(at:folder) }
                let parameters = IrodoriVoiceGenerationParameters(caption:"",text:"明日も晴れです。",seed:21,steps:4,speed:1)
                let voice = prepared.voice
                let data = try await IrodoriRuntime.shared.withCPUForTesting {
                    try await VoicevoxCore.shared.withIrodoriVoicePreparation {
                        try await IrodoriRuntime.shared.synthesizeWithOwnedModel(text:parameters.text,generation:parameters,referenceOverride:voice)
                    }
                }
                try assertAudio(data)
                let output = root.appendingPathComponent("followup-\(index).wav");try data.write(to:output)
                let audit = await IrodoriRuntime.shared.successfulVoiceForTesting()
                XCTAssertEqual(audit["speed"],"1.0");XCTAssertEqual(audit["seed"],"21")
                XCTAssertEqual(audit["voiceSHA256"],try IrodoriVoiceAssetStore.streamHash(voice,maximum:IrodoriVoiceAssetStore.maximumVoiceBytes))
                cases.append(["referenceGenerationSpeed":speed,"referenceSeconds":try IrodoriReferenceAudioStore.waveDuration(wav),"referenceSHA256":try IrodoriVoiceAssetStore.streamHash(wav,maximum:256*1024*1024),"followupText":parameters.text,"followupSeed":21,"followupSpeed":1,"followupSeconds":try IrodoriReferenceAudioStore.waveDuration(output),"native":audit])
            }
            await IrodoriRuntime.shared.unloadModel()
            let proof = try JSONSerialization.data(withJSONObject:["reusedPriorGeneratedAudio":true,"cases":cases,"backend":"DEBUG Simulator CPU","scope":"one text, one seed, two reference speeds; no generalization"],options:[.prettyPrinted,.sortedKeys])
            try proof.write(to:root.appendingPathComponent("proof.json"))
            print("IRODORI_SPEED_TRANSFER "+String(decoding:proof,as:UTF8.self))
        } catch { await IrodoriRuntime.shared.unloadModel();throw error }
    }

    @MainActor func testRealMediaRangeVoiceAndGenerationParametersOnExistingMF() async throws {
        guard IrodoriRuntime.supportsCPUTest else { throw XCTSkip("Requires DEBUG simulator CPU backend") }
        let fm=FileManager.default; let temp=fm.temporaryDirectory
        let main=temp.appendingPathComponent("IrodoriNativeTestModel.gguf")
        let reference=temp.appendingPathComponent("ReferenceFloat32Fixture.wav")
        guard fm.fileExists(atPath:main.path),fm.fileExists(atPath:reference.path) else { throw XCTSkip("Provide existing permitted model/reference in dedicated simulator") }
        let evidence=temp.appendingPathComponent("NativeParametersEvidence")
        try fm.createDirectory(at:evidence,withIntermediateDirectories:true)
        try fm.createDirectory(at:IrodoriConfiguration.directory,withIntermediateDirectories:true)
        let link=IrodoriConfiguration.directory.appendingPathComponent("parameters-native-"+UUID().uuidString+".gguf")
        try fm.createSymbolicLink(at:link,withDestinationURL:main)
        let previous=UserDefaults.standard.object(forKey:"IrodoriConfiguration")
        let realm=try Realm(configuration:.init(inMemoryIdentifier:UUID().uuidString,objectTypes:[RealmSpeakerSetting.self,RealmIrodoriVoiceAsset.self,CreamAsset.self]))
        let speaker=RealmSpeakerSetting();speaker.name="native-range-parameter-fixture";speaker.type="IRODORI";speaker.voiceIdentifier="irodori"
        try realm.write { realm.add(speaker) }
        let store=IrodoriVoiceAssetStore.shared;store.refresh(realm:realm)
        let configuration=realm.configuration
        let backend=IrodoriNativeVoicePreparer(testingCPU:true)
        let ui=IrodoriVoiceRegistrationModel(speakerID:speaker.name,backend:backend,realmProvider:{try Realm(configuration:configuration)})
        defer {
            ui.close();realm.refresh()
            for row in realm.objects(RealmIrodoriVoiceAsset.self) {
                if let file=row.voiceFile?.filePath { try? fm.removeItem(at:file) }
                try? fm.removeItem(at:store.originalsDirectory.appendingPathComponent(row.id))
            }
            try? fm.removeItem(at:link)
            if let previous { UserDefaults.standard.set(previous,forKey:"IrodoriConfiguration") } else { UserDefaults.standard.removeObject(forKey:"IrodoriConfiguration") }
        }
        IrodoriConfiguration(model:link.lastPathComponent).save()
        let core=VoicevoxCore.shared
        do {
            ui.activate();try await wait {ui.capabilities != nil}
            let caps=try XCTUnwrap(ui.capabilities)
            XCTAssertEqual(caps.defaultSteps,4);XCTAssertNotNil(caps.speed);XCTAssertNil(caps.captionWeight)
            ui.inspectMedia(source:reference);try await wait {!ui.busy}
            XCTAssertNotNil(ui.media,ui.status)
            ui.mediaStart=0.25;ui.mediaEnd=1.25
            let expected=evidence.appendingPathComponent("selected-range.wav")
            if fm.fileExists(atPath:expected.path) {try fm.removeItem(at:expected)}
            try IrodoriMediaImporter.extract(try XCTUnwrap(ui.media),start:0.25,end:1.25,destination:expected)
            let selectedHash=try IrodoriVoiceAssetStore.streamHash(expected,maximum:256*1024*1024)
            XCTAssertEqual(try IrodoriReferenceAudioStore.waveDuration(expected),1,accuracy:0.0001)
            ui.previewMedia();try await wait {!ui.busy};XCTAssertTrue(ui.playing,ui.status);ui.stopAudio()
            XCTAssertTrue(ui.status.contains("試聴"),ui.status)
            ui.prepareMedia();try await wait {!ui.busy}
            let candidate=try XCTUnwrap(ui.candidate,ui.status)
            let original=try XCTUnwrap(candidate.originalPackage)
            let manifest=try JSONDecoder().decode(IrodoriReferenceAudioStore.Manifest.self,from:Data(contentsOf:original.appendingPathComponent("manifest.json")))
            XCTAssertEqual(manifest.originalFileSHA256,selectedHash)
            XCTAssertEqual(Double(manifest.frames)/Double(manifest.canonicalFormat.sampleRate),1,accuracy:0.0001)
            let voiceHash=try IrodoriVoiceAssetStore.streamHash(candidate.voice,maximum:IrodoriVoiceAssetStore.maximumVoiceBytes)
            try assertAudio(await backend.audition(voice:candidate.voice,identifier:nil,text:"はい。"))
            ui.name="native-selected-range";ui.adopt();try await wait {!ui.busy};try await wait {ui.rows.contains {$0.id == ui.lastRegisteredID}};ui.choose(try XCTUnwrap(ui.rows.first {$0.id == ui.lastRegisteredID}));realm.refresh()
            let id=speaker.voiceIdentifier;XCTAssertNotEqual(id,"irodori");XCTAssertNotNil(UUID(uuidString:id))
            let resolved=try store.resolve(voiceIdentifier:id);XCTAssertEqual(resolved.voiceSHA256,voiceHash)
            let playback=try await IrodoriRuntime.shared.withCPUForTesting {
                try await core.synthesizeBlock(request:.init(key:VoicevoxDiskCacheStore.key(text:"はい。",styleId:IrodoriConfiguration.styleID,voiceIdentifier:id),text:"はい。",styleId:IrodoriConfiguration.styleID,voiceIdentifier:id))
            }
            try assertAudio(playback);try playback.write(to:evidence.appendingPathComponent("range-voice-playback.wav"))
            let played=await IrodoriRuntime.shared.successfulVoiceForTesting()
            XCTAssertEqual(played["uuid"],id);XCTAssertEqual(played["voiceSHA256"],voiceHash);XCTAssertEqual(played["engine"],"IRODORI")
            var cases:[[String:Any]]=[]
            for (index,speed,seed) in [(0,0.75,Int64(11)),(1,1.25,Int64(11)),(2,1.25,Int64(12))] {
                ui.caption="落ち着いた自然な声。";ui.sampleText="今日は晴れです。";ui.generationSpeed=speed;ui.seed=String(seed);ui.steps=caps.defaultSteps
                ui.candidate = try await backend.prepare(source:nil,generation:.init(caption:ui.caption,text:ui.sampleText,seed:seed,steps:Int64(ui.steps),speed:speed),directory:temp.appendingPathComponent("DiagnosticGeneration-"+UUID().uuidString))
                let generated=try XCTUnwrap(ui.candidate,ui.status)
                let audit=await IrodoriRuntime.shared.successfulVoiceForTesting()
                XCTAssertEqual(audit["generation"],"true");XCTAssertEqual(audit["seed"],String(seed));XCTAssertEqual(audit["steps"],"4");XCTAssertEqual(audit["speed"],String(speed));XCTAssertEqual(audit["captionWeight"],"not-set")
                XCTAssertEqual(audit["captionSHA256"],IrodoriVoiceAssetStore.digest(Data(ui.caption.utf8)))
                let wav=try XCTUnwrap(generated.audition)
                let bytes=try Data(contentsOf:wav);try assertAudio(bytes)
                let seconds=try IrodoriReferenceAudioStore.waveDuration(wav)
                ui.auditionSource()
                XCTAssertEqual(ui.lastPlaybackSHA256,IrodoriVoiceAssetStore.digest(bytes))
                XCTAssertTrue(ui.playing,ui.status); ui.stopAudio()
                let afterAudition = await IrodoriRuntime.shared.successfulVoiceForTesting()
                XCTAssertEqual(afterAudition,audit,"Source audition must not generate another utterance")
                let package=try XCTUnwrap(generated.originalPackage)
                let saved=try JSONDecoder().decode(IrodoriReferenceAudioStore.Manifest.self,from:Data(contentsOf:package.appendingPathComponent("manifest.json")))
                let nativeWav=generated.directory.appendingPathComponent("reference.wav")
                XCTAssertEqual(try IrodoriVoiceAssetStore.streamHash(nativeWav,maximum:256*1024*1024),audit["wavSHA256"])
                XCTAssertEqual(saved.originalFileSHA256,audit["wavSHA256"])
                XCTAssertEqual(IrodoriVoiceAssetStore.digest(bytes),saved.canonicalFileSHA256)
                try Data(contentsOf:nativeWav).write(to:evidence.appendingPathComponent("generation-\(index)-native.wav"))
                try bytes.write(to:evidence.appendingPathComponent("generation-\(index).wav"))
                cases.append(["case":index,"speed":speed,"seed":seed,"seconds":seconds,"nativeSuccess":audit,"canonicalWavSHA256":IrodoriVoiceAssetStore.digest(bytes),"storage":saved.storage.rawValue,"precisionDecision":saved.decision,"canonicalBits":saved.canonicalFormat.bits,"quantizationApplied":saved.quantizationApplied,"appliedMaximumAbsoluteError":saved.appliedMaximumAbsoluteError])
                XCTAssertEqual(speaker.voiceIdentifier,id,"Unadopted generated candidates must not replace the selected range voice")
                ui.cancel()
            }
            XCTAssertGreaterThan(try XCTUnwrap(cases[0]["seconds"] as? Double),try XCTUnwrap(cases[1]["seconds"] as? Double))
            let seed11=try XCTUnwrap(cases[1]["nativeSuccess"] as? [String:String])
            let seed12=try XCTUnwrap(cases[2]["nativeSuccess"] as? [String:String])
            XCTAssertNotEqual(seed11["wavSHA256"],seed12["wavSHA256"],"Different seed at the same speed must reach native synthesis")
            let invalid=temp.appendingPathComponent("UnsupportedMF-"+UUID().uuidString)
            do {
                _ = try await backend.prepare(source:nil,generation:.init(caption:"自然な声",text:"はい。",seed:1,steps:4,speed:1,captionWeight:3),directory:invalid)
                XCTFail("MF must reject inference-time caption guidance")
            } catch { XCTAssertFalse(fm.fileExists(atPath:invalid.path)) }
            await IrodoriRuntime.shared.unloadModel()
            let final=await IrodoriRuntime.shared.modelSnapshot();XCTAssertFalse(final.loaded)
            let vo=await core.modelLifecycleSnapshot();XCTAssertEqual(vo.loadedModels,0)
            let proof:[String:Any]=["rangeStart":0.25,"rangeEnd":1.25,"selectedWavSHA256":selectedHash,"originalDecision":manifest.decision,"uuid":id,"voiceSHA256":voiceHash,"playback":played,"generationCases":cases,"MFcaptionWeightSupported":false,"unsupportedWeightRejected":true,"fallback":false,"heavyModelsReleased":!final.loaded,"backend":"DEBUG Simulator CPU"]
            let json=try JSONSerialization.data(withJSONObject:proof,options:[.prettyPrinted,.sortedKeys])
            try json.write(to:evidence.appendingPathComponent("proof.json"))
            let attachment=XCTAttachment(data:json,uniformTypeIdentifier:"public.json");attachment.name="Native range and parameters";attachment.lifetime = .keepAlways;add(attachment)
            print("IRODORI_NATIVE_PARAMETERS "+String(decoding:json,as:UTF8.self))
        } catch {
            ui.cancel();await IrodoriRuntime.shared.unloadModel();try? await core.suspendForEngineSwitch();try? await core.resumeAfterEngineSwitch();throw error
        }
    }

}
#endif

#if targetEnvironment(simulator)
extension IrodoriVoiceRegistrationTest {
    @MainActor func testGeneratedSourceAutomaticallyPreviewsButDoesNotAdoptAndRetainsOldCandidateWhilePreparing() async throws {
        let backend = Backend(delay: 80_000_000), fixture = try Fixture(backend: backend, isForeground: { true })
        defer { fixture.cleanup() }
        let model = fixture.viewModel; model.activate(); try await wait { model.capabilities != nil }
        XCTAssertEqual(model.sampleText, "窓のそばに読みかけの本があります。")
        XCTAssertEqual(IrodoriVoiceGenerationParameters().text, model.sampleText)
        model.prepare(); try await wait { !model.busy }
        let first = try XCTUnwrap(model.candidate), hash = IrodoriVoiceAssetStore.digest(try Data(contentsOf: first.audition!))
        XCTAssertEqual(model.lastPlaybackSHA256, hash)
        XCTAssertEqual(fixture.realm.objects(RealmIrodoriVoiceAsset.self).count, 0)
        model.caption = "Second fixture"; model.prepare()
        XCTAssertEqual(model.candidate?.directory, first.directory)
        try await wait { !model.busy }
        XCTAssertNotEqual(model.candidate?.directory, first.directory)
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.directory.path))
    }
    @MainActor func testDeferredSE2VoicePreviewsBeforeEncodingAndCancellationKeepsCandidate() async throws {
        let backend = DeferredEncodingBackend(), fixture = try Fixture(backend: backend, isForeground: { true })
        defer { fixture.cleanup() }
        let model = fixture.viewModel
        model.activate(); try await wait { model.capabilities != nil }
        model.prepare(); try await wait { !model.busy }
        let draft = try XCTUnwrap(model.candidate)
        XCTAssertTrue(draft.needsVoiceEncoding)
        XCTAssertFalse(FileManager.default.fileExists(atPath: draft.voice.path))
        XCTAssertEqual(model.lastPlaybackSHA256, IrodoriVoiceAssetStore.digest(try Data(contentsOf: XCTUnwrap(draft.audition))))
        let conversionsAfterPreview = await backend.conversionCount
        XCTAssertEqual(conversionsAfterPreview, 0)

        model.name = "Deferred voice"
        model.adopt(); try await wait { model.convertingVoice }
        XCTAssertTrue(model.adopting)
        fixture.realm.refresh()
        XCTAssertTrue(fixture.realm.objects(RealmIrodoriVoiceAsset.self).isEmpty)
        model.cancelVoiceConversion(); try await wait { !model.busy }
        XCTAssertEqual(model.candidate?.directory, draft.directory)
        XCTAssertEqual(model.candidate?.needsVoiceEncoding, true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: draft.voice.path))
        model.adopt(); try await wait { model.convertingVoice }; try await wait { !model.busy }
        XCTAssertNotNil(model.lastRegisteredID)
        XCTAssertNil(model.candidate)
        fixture.realm.refresh()
        XCTAssertEqual(fixture.realm.objects(RealmIrodoriVoiceAsset.self).count, 1)
    }

    @MainActor func testDeferredSE2VoiceConversionFromConfirmationIsReusedOnRegister() async throws {
        let backend = DeferredEncodingBackend(), fixture = try Fixture(backend: backend, isForeground: { true })
        defer { fixture.cleanup() }
        let model = fixture.viewModel
        model.activate(); try await wait { model.capabilities != nil }
        model.prepare(); try await wait { !model.busy }
        model.audition(); try await wait { model.convertingVoice }; try await wait { !model.busy }
        let usedVoice = await backend.auditionUsedEncodedVoice
        XCTAssertTrue(usedVoice)
        XCTAssertEqual(model.candidate?.needsVoiceEncoding, false)
        model.name = "Verified voice"; model.adopt(); try await wait { !model.busy }
        let conversions = await backend.conversionCount
        XCTAssertEqual(conversions, 1)
        XCTAssertNotNil(model.lastRegisteredID)
    }

    @MainActor func testGeneratedSourceDoesNotAutomaticallyPreviewWhenNotActive() async throws {
        let backend = Backend(), fixture = try Fixture(backend: backend)
        defer { fixture.cleanup() }
        let config = fixture.realm.configuration
        let model = IrodoriVoiceRegistrationModel(speakerID: "fixture", backend: backend, store: fixture.store,
            realmProvider: { try Realm(configuration: config) }, isForeground: { false })
        defer { model.close() }
        model.activate(); try await wait { model.capabilities != nil }
        model.prepare(); try await wait { !model.busy }
        XCTAssertNotNil(model.candidate); XCTAssertFalse(model.playing); XCTAssertTrue(model.lastPlaybackSHA256.isEmpty)
    }
    @MainActor func testIndicatorPlacementKeepsPortraitAboveStatusIconsAndLandscapeInset() {
        let portrait = ActivityIndicatorPlacement.frame(bounds: CGRect(x:0,y:0,width:440,height:956), safeArea: .init(top:62,left:0,bottom:34,right:0), statusBarHeight:62)
        XCTAssertEqual(portrait.minY, 12); XCTAssertLessThan(portrait.maxY, 20); XCTAssertEqual(portrait.maxX, 376)
        let landscape = ActivityIndicatorPlacement.frame(bounds: CGRect(x:0,y:0,width:956,height:440), safeArea:.init(top:0,left:62,bottom:21,right:62), statusBarHeight:0)
        XCTAssertEqual(landscape.minY,8); XCTAssertGreaterThan(landscape.minX,62); XCTAssertLessThan(landscape.maxX,894)
        let se = ActivityIndicatorPlacement.frame(bounds:CGRect(x:0,y:0,width:375,height:667),safeArea:.init(top:20,left:0,bottom:0,right:0),statusBarHeight:20)
        XCTAssertEqual(se.maxX,359); XCTAssertGreaterThanOrEqual(se.minY,2)
        let notch = ActivityIndicatorPlacement.frame(bounds: CGRect(x:0,y:0,width:375,height:812), safeArea:.init(top:44,left:0,bottom:34,right:0),statusBarHeight:44)
        XCTAssertEqual(notch.minY,6); XCTAssertEqual(notch.minX,271)
        XCTAssertEqual(se.minY,2)

    }
}
#endif

#if targetEnvironment(simulator)
extension IrodoriVoiceRegistrationTest {
    @MainActor func testLateGenerationAfterLeavingAndReopeningDoesNotAutoplay() async throws {
        struct Late: IrodoriVoicePreparing {
            let source = IrodoriVoiceRegistrationUITestFixture.Backend(delay: 150_000_000)
            func capabilities() async throws -> IrodoriVoiceCapabilities { try await source.capabilities() }
            func prepare(source: URL?, generation: IrodoriVoiceGenerationParameters?, directory: URL) async throws -> IrodoriPreparedVoice {
                let backend = self.source
                return try await Task.detached { try await backend.prepare(source: source, generation: generation, directory: directory) }.value
            }
            func audition(voice: URL?, identifier: String?, text: String) async throws -> Data { try await source.audition(voice: voice, identifier: identifier, text: text) }
            func cancel() {}
        }
        let fixture = try Fixture(backend: Late()); defer { fixture.cleanup() }
        let model = fixture.viewModel; model.activate(); try await wait { model.capabilities != nil }
        model.prepare(); try await Task.sleep(nanoseconds: 20_000_000)
        model.close(); model.activate()
        try await wait { !model.busy }
        XCTAssertNil(model.candidate); XCTAssertFalse(model.playing); XCTAssertTrue(model.lastPlaybackSHA256.isEmpty)
        XCTAssertEqual(fixture.realm.objects(RealmIrodoriVoiceAsset.self).count,0)
    }
}
#endif

#if targetEnvironment(simulator)
extension IrodoriVoiceRegistrationTest {
    @MainActor func testShareDismissalCleansArchiveAfterSheetClearsItsBinding() async throws {
        let fixture = try Fixture(backend: Backend(), isForeground: { true }); defer { fixture.cleanup() }
        let model = fixture.viewModel; model.activate(); try await wait { model.capabilities != nil }
        model.prepare(); try await wait { !model.busy }; model.stopAudio(); model.adopt(); try await wait { !model.busy }
        try await wait { model.rows.contains { $0.id == model.lastRegisteredID } }
        let row = try XCTUnwrap(model.rows.first { $0.id == model.lastRegisteredID })
        model.export(row, includeOriginal: false); try await wait { !model.busy }
        let result = try XCTUnwrap(model.shareOutput)
        XCTAssertTrue(FileManager.default.fileExists(atPath: result.archive.path))
        model.shareOutput = nil // SwiftUI clears the sheet binding before onDismiss.
        model.clearShareOutput()
        XCTAssertFalse(FileManager.default.fileExists(atPath: result.directory.path))
    }
}
#endif

#if targetEnvironment(simulator)
extension IrodoriVoiceRegistrationTest {
    func testTabletAndExpandedPhoneIndicatorStaysBeforeContentWithoutMovingPhoneLayout() {
        for size in [CGSize(width:820,height:1180), CGSize(width:1180,height:820), CGSize(width:380,height:1180)] {
            let frame = ActivityIndicatorPlacement.frame(bounds:CGRect(origin:.zero,size:size),safeArea:.init(top:24,left:0,bottom:20,right:0),statusBarHeight:24,isPad:true)
            XCTAssertEqual(frame.maxY,22); XCTAssertEqual(frame.maxX,size.width-16)
            XCTAssertGreaterThanOrEqual(frame.minX,8)
        }
        let expanded = ActivityIndicatorPlacement.frame(bounds:CGRect(x:0,y:0,width:800,height:900),safeArea:.init(top:30,left:0,bottom:20,right:0),statusBarHeight:30)
        XCTAssertEqual(expanded.maxY,28)
        let full = ActivityIndicatorPlacement.frame(bounds:CGRect(x:0,y:0,width:1000,height:700),safeArea:.zero,statusBarHeight:0,isPad:true)
        XCTAssertEqual(full.minY,2)
        let floating = ActivityIndicatorPlacement.frame(bounds:CGRect(x:0,y:0,width:500,height:700),safeArea:.zero,statusBarHeight:24,isPad:true)
        XCTAssertEqual(floating.minY,2,"A window without its own top safe area must not use a global status-bar height")
        let phone = ActivityIndicatorPlacement.frame(bounds:CGRect(x:0,y:0,width:956,height:440),safeArea:.init(top:0,left:62,bottom:21,right:62),statusBarHeight:0)
        XCTAssertEqual(phone.minX,830); XCTAssertEqual(phone.minY,8)
    }
}
#endif

#if targetEnvironment(simulator)
extension IrodoriVoiceRegistrationTest {
    @MainActor func testCreatorMethodsKeepIndependentInputAndCandidateDrafts() async throws {
        let fixture = try Fixture(backend: Backend()); defer { fixture.cleanup() }
        let drafts = IrodoriCreatorDrafts(generation: fixture.viewModel)
        let gen = drafts.generation, file = drafts.file
        XCTAssertFalse(gen === file)
        gen.caption = "generation caption"; gen.seed = "27"; gen.name = "generation name"
        file.name = "file name"; file.sampleText = "ファイルの試聴文。"
        gen.activate(); try await wait { gen.capabilities != nil }
        gen.prepare(); try await wait { !gen.busy }
        let directory = try XCTUnwrap(gen.candidate?.directory)
        gen.pauseDraft()
        XCTAssertFalse(gen.playing); XCTAssertEqual(gen.candidate?.directory, directory)
        file.activate(); try await wait { file.capabilities != nil }
        XCTAssertNil(file.candidate); XCTAssertEqual(file.name, "file name")
        XCTAssertEqual(gen.caption, "generation caption"); XCTAssertEqual(gen.seed,"27")
        XCTAssertEqual(gen.name,"generation name"); XCTAssertTrue(FileManager.default.fileExists(atPath: directory.path))
        file.close()
    }
    @MainActor func testCreatorPauseCancelsWorkWithoutReplacingPreviousCandidate() async throws {
        let fixture = try Fixture(backend: Backend(delay: 100_000_000)); defer { fixture.cleanup() }
        let model = fixture.viewModel; model.activate(); try await wait { model.capabilities != nil }
        model.prepare(); try await wait { !model.busy }; let candidate = try XCTUnwrap(model.candidate?.directory)
        model.prepare(); model.pauseDraft(); try await wait { !model.busy }
        XCTAssertEqual(model.candidate?.directory,candidate); XCTAssertFalse(model.playing)
        model.activate(); try await wait { model.capabilities != nil }
        XCTAssertEqual(model.candidate?.directory,candidate)
    }
    @MainActor func testCreatorPausePreservesClipButExplicitCancelDiscardsIt() async throws {
        let fixture = try Fixture(backend: Backend()); defer { fixture.cleanup() }
        let model=fixture.viewModel
        let source=fixture.root.appendingPathComponent("draft-source.wav")
        try IrodoriRuntime.referenceWav([Float](repeating:0.1,count:144000),rate:48000).write(to:source)
        model.inspectMedia(source:source);try await wait {!model.busy}
        model.mediaStart=1;model.mediaEnd=2
        let directory=try XCTUnwrap(model.media?.directory)
        model.previewMedia();model.pauseDraft();try await wait {!model.busy}
        XCTAssertEqual(model.media?.directory,directory);XCTAssertEqual(model.mediaStart,1);XCTAssertEqual(model.mediaEnd,2)
        XCTAssertFalse(model.playing);XCTAssertTrue(FileManager.default.fileExists(atPath:directory.path))
        model.cancel();XCTAssertNil(model.media);XCTAssertFalse(FileManager.default.fileExists(atPath:directory.path))
    }
    @MainActor func testCreatorLifetimeCleansCandidateOnlyAfterWholeFlowLeaves() async throws {
        let fixture = try Fixture(backend:Backend());defer {fixture.cleanup()}
        var drafts:IrodoriCreatorDrafts? = IrodoriCreatorDrafts(generation:fixture.viewModel)
        let model=try XCTUnwrap(drafts?.generation)
        model.activate();try await wait {model.capabilities != nil};model.prepare();try await wait {!model.busy}
        let directory=try XCTUnwrap(model.candidate?.directory)
        model.pauseDraft();XCTAssertTrue(FileManager.default.fileExists(atPath:directory.path))
        drafts=nil
        try await wait {model.candidate == nil}
        XCTAssertFalse(FileManager.default.fileExists(atPath:directory.path))
    }
}
#endif


#if targetEnvironment(simulator)
extension IrodoriVoiceRegistrationTest {
    @MainActor func testVoiceImportResultDefersForExistingNoticeAndContainerTransitions() async {
        let content = UIViewController()
        let navigation = UINavigationController(rootViewController: content)
        let tabs = UITabBarController(); tabs.viewControllers = [navigation]
        let startup = UIViewController()
        let window = UIWindow(frame: UIScreen.main.bounds); window.rootViewController = startup; window.makeKeyAndVisible()
        defer { window.isHidden = true }
        await withCheckedContinuation { continuation in
            startup.present(tabs, animated: false) { continuation.resume() }
        }
        XCTAssertNil(IrodoriImportResultPresenter.readyController(startup))
        XCTAssertTrue(IrodoriImportResultPresenter.readyController(in: window, registeredRoot: tabs) === content)
        let notice = UIViewController()
        await withCheckedContinuation { continuation in
            content.present(notice, animated: false) { continuation.resume() }
        }
        XCTAssertNil(IrodoriImportResultPresenter.readyController(in: window, registeredRoot: tabs))
        await withCheckedContinuation { continuation in
            notice.dismiss(animated: false) { continuation.resume() }
        }
        XCTAssertTrue(IrodoriImportResultPresenter.readyController(in: window, registeredRoot: tabs) === content)
    }
}

#endif


#if targetEnvironment(simulator)
extension IrodoriVoiceRegistrationTest {
    func testAdditionalRecentsAreThreeUniqueIDsInSelectionOrder() {
        let recent = SpeakerSelectionRecents(); for id in ["a", "b", "c", "d", "b"] { recent.remember(id) }
        XCTAssertEqual(recent.ids, ["b", "d", "c"]); recent.remember(""); XCTAssertEqual(recent.ids, ["b", "d", "c"])
        XCTAssertTrue(SpeakerSelectionRecents().ids.isEmpty)
    }
    func testAdditionalReaderColorDefaultAndPersistedOnOff() throws {
        let suite = "AdditionalColorFixture-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite)); defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertFalse(ReaderAudioColorPreference.read(from: defaults))
        ReaderAudioColorPreference.write(true, to: defaults)
        XCTAssertTrue(ReaderAudioColorPreference.read(from: try XCTUnwrap(UserDefaults(suiteName: suite))))
        ReaderAudioColorPreference.write(false, to: defaults)
        XCTAssertFalse(ReaderAudioColorPreference.read(from: defaults))
    }
}
#endif


#if targetEnvironment(simulator)
extension IrodoriVoiceRegistrationTest {
    @MainActor func testAdditionalSpeakerPreviewStopsOnExitWithoutChangingNovel() throws {
        let config = Realm.Configuration(inMemoryIdentifier: "shared-picker-" + UUID().uuidString, schemaVersion: RealmUtil.currentSchemaVersion)
        try RealmUtil.withTemporaryRealmForTesting(configuration: config) {
            let db = try Realm(configuration: config); let setting = RealmSpeakerSetting(); setting.name = "fixture-system"; setting.type = "AVSpeechSynthesizer"
            setting.voiceIdentifier = AVSpeechSynthesisVoice.speechVoices().first?.identifier ?? ""; setting.locale = "ja-JP"
            let novel = RealmNovel(); novel.novelID = "fixture-novel"; novel.defaultSpeakerID = setting.name
            try db.write { db.add(setting); db.add(novel) }
            let picker = SpeakerSelectionViewController(style: .insetGrouped)
            picker.audition(setting.name); XCTAssertTrue(picker.isAuditioning)
            picker.stopAudition(); XCTAssertFalse(picker.isAuditioning)
            picker.viewWillDisappear(false); XCTAssertFalse(picker.isAuditioning)
            XCTAssertEqual(novel.defaultSpeakerID, "fixture-system")
        }
    }
    @MainActor func testAdditionalSideRailIndicatorFourGeometryFixturesKeepOtherDevicesUnchanged() {
        let cases: [(String, CGSize)] = [("closed-portrait", CGSize(width: 466, height: 678)), ("closed-landscape", CGSize(width: 678, height: 466)), ("open-portrait", CGSize(width: 669, height: 951)), ("open-landscape", CGSize(width: 951, height: 669))]
        for (name, size) in cases {
            let bounds = CGRect(origin: .zero, size: size)
            let frame = ActivityIndicatorPlacement.frame(bounds: bounds, safeArea: UIEdgeInsets(top: 0, left: 0, bottom: 34, right: 84), statusBarHeight: 2)
            XCTAssertGreaterThan(frame.midX, bounds.midX);
            if name == "closed-portrait" { XCTAssertLessThanOrEqual(frame.maxX, bounds.maxX - 84) }; XCTAssertGreaterThan(frame.minY, 2); XCTAssertLessThan(frame.maxX, bounds.maxX)
            let image = UIGraphicsImageRenderer(size: size).image { context in
                UIColor.systemBackground.setFill(); context.fill(bounds)
                UIColor.secondarySystemBackground.setFill(); context.fill(CGRect(x: size.width - 84, y: 0, width: 84, height: size.height))
                UIColor.systemOrange.setFill(); context.fill(frame)
                (name + "\nGeometry fixture, not an OS posture screenshot\nPublic side-rail inset: 84pt").draw(in: CGRect(x: 16, y: 100, width: size.width - 116, height: 140), withAttributes: [.font: UIFont.systemFont(ofSize: 16), .foregroundColor: UIColor.label])
            }
            let attachment = XCTAttachment(image: image); attachment.name = "side-rail-geometry-" + name; attachment.lifetime = .keepAlways; add(attachment)
        }
        XCTAssertEqual(ActivityIndicatorPlacement.frame(bounds: CGRect(x: 0, y: 0, width: 440, height: 956), safeArea: .zero, statusBarHeight: 62).origin, CGPoint(x: 336, y: 12))
        XCTAssertEqual(ActivityIndicatorPlacement.frame(bounds: CGRect(x: 0, y: 0, width: 820, height: 1180), safeArea: UIEdgeInsets(top: 32, left: 0, bottom: 20, right: 0), statusBarHeight: 32, isPad: true).origin, CGPoint(x: 764, y: 27))
    }
}
#endif

#if targetEnvironment(simulator)
extension IrodoriVoiceRegistrationTest {
    @MainActor func testAdditionalLibraryReloadsAfterDeleteAndExplicitZIPImport() async throws {
        let fixture = try Fixture(backend: Backend()); defer { fixture.cleanup() }
        let model = fixture.viewModel; model.activate(); try await wait { model.capabilities != nil }
        model.prepare(); try await wait { !model.busy }; model.stopAudio(); model.adopt(); try await wait { !model.busy }
        try await wait { model.rows.contains { $0.id == model.lastRegisteredID } }
        let row = try XCTUnwrap(model.rows.first { $0.id == model.lastRegisteredID })
        let output = try fixture.store.exportVoice(realm: fixture.realm, voiceID: row.id, includeOriginal: true)
        defer { try? FileManager.default.removeItem(at: output.directory) }
        let speaker = try XCTUnwrap(fixture.realm.object(ofType: RealmSpeakerSetting.self, forPrimaryKey: "fixture"))
        try fixture.realm.write { speaker.voiceIdentifier = "irodori" }
        model.reload(); try await wait { model.selectedID != row.id }
        model.permanentlyDelete(row); try await wait { !model.rows.contains { $0.id == row.id } }
        model.importSharedVoice(output.archive); try await wait { !model.busy }
        try await wait { model.rows.contains { $0.id != row.id && $0.name == row.name } }
        XCTAssertNil(fixture.realm.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: row.id))
        XCTAssertEqual(model.rows.filter { $0.name == row.name }.count, 1)
    }
}
#endif

#if targetEnvironment(simulator)
extension IrodoriVoiceRegistrationTest {
    @MainActor func testRefinedMediaRangeUndoAllPauseAndDifferentFileReset() async throws {
        let fixture = try Fixture(backend: Backend()); defer { fixture.cleanup() }
        let source = fixture.root.appendingPathComponent("range-a.wav")
        let bytes = try IrodoriRuntime.referenceWav([Float](repeating: 0.1, count: 48000 * 4), rate: 48000)
        try bytes.write(to: source)
        let model = fixture.viewModel; model.inspectMedia(source: source); try await wait { !model.busy }
        XCTAssertNil(model.previousMediaRange)
        model.mediaStart = 0.5; model.mediaEnd = 2.5; model.mediaRangeEdited()
        model.undoMediaRange(); XCTAssertEqual(model.mediaStart, 0); XCTAssertEqual(model.mediaEnd, 4, accuracy: 0.01); XCTAssertNil(model.previousMediaRange)
        model.mediaStart = 1; model.mediaEnd = 3; model.mediaRangeEdited()
        model.resetMediaRange(); XCTAssertEqual(model.mediaStart, 0); XCTAssertEqual(model.mediaEnd, 4, accuracy: 0.01)
        model.undoMediaRange(); XCTAssertEqual(model.mediaStart, 1); XCTAssertEqual(model.mediaEnd, 3)
        model.previewMedia(); try await wait { !model.busy }; model.pauseOrResumeMedia(); XCTAssertTrue(model.mediaPaused)
        let position = try XCTUnwrap(model.mediaPosition)
        model.setMediaBoundary(start: true); XCTAssertFalse(model.playing); XCTAssertFalse(model.mediaPaused)
        XCTAssertEqual(model.mediaStart, position, accuracy: 0.1)
        model.undoMediaRange(); XCTAssertEqual(model.mediaStart, 1); XCTAssertEqual(model.mediaEnd, 3)
        model.mediaEnd = 1; model.mediaRangeEdited(); model.undoMediaRange(); XCTAssertEqual(model.mediaEnd, 3)
        let other = fixture.root.appendingPathComponent("range-b.wav"); try bytes.write(to: other)
        model.inspectMedia(source: other); try await wait { !model.busy }
        XCTAssertNil(model.previousMediaRange); XCTAssertEqual(model.mediaStart, 0); XCTAssertNil(model.mediaPosition)
        model.cancel(); XCTAssertNil(model.previousMediaRange); XCTAssertNil(model.media)
        XCTAssertEqual(try Data(contentsOf: source), bytes)
    }
    func testRefinedDuoPortraitAvoidsSystemRailAndCoordinatesStayLocal() {
        let frame = ActivityIndicatorPlacement.frame(bounds: CGRect(x: 0, y: 0, width: 466, height: 678), safeArea: .init(top: 0, left: 0, bottom: 34, right: 84), statusBarHeight: 2)
        XCTAssertEqual(frame.origin, CGPoint(x: 334, y: 40)); XCTAssertLessThanOrEqual(frame.maxX, 382)
        XCTAssertEqual(ActivityIndicatorPlacement.frame(bounds: CGRect(x: 0, y: 0, width: 466, height: 678), safeArea: .init(top: 0, left: 0, bottom: 34, right: 84), statusBarHeight: 0), frame, "A temporarily unavailable scene status-bar frame must not send the side-rail layout to the phone fallback")
        let shifted = ActivityIndicatorPlacement.frame(bounds: CGRect(x: 100, y: 50, width: 466, height: 678), safeArea: .init(top: 0, left: 0, bottom: 34, right: 84), statusBarHeight: 2)
        XCTAssertEqual(shifted, frame.offsetBy(dx: 100, dy: 50))
        for (size, y) in [(CGSize(width: 678, height: 466), CGFloat(46)), (CGSize(width: 951, height: 669), CGFloat(14))] {
            XCTAssertEqual(ActivityIndicatorPlacement.frame(bounds: CGRect(origin: .zero, size: size), safeArea: .init(top: 0, left: 0, bottom: 34, right: 84), statusBarHeight: 2).minY, y)
        }
    }
}
#endif

#if targetEnvironment(simulator)
extension IrodoriVoiceRegistrationTest {
    @MainActor func testClarityConfirmationTextNeverChangesGenerationCandidateOrSpeakerSentence() async throws {
        let backend = Backend(), fixture = try Fixture(backend: backend); defer { fixture.cleanup() }
        let model = fixture.viewModel; model.confirmationText = "発話設定のテスト文。"; model.activate(); try await wait { model.capabilities != nil }
        model.caption = "生成の説明。"; model.sampleText = "生成に使う文章。"; model.prepare(); try await wait { !model.busy }; model.stopAudio()
        let candidate = try XCTUnwrap(model.candidate); let hash = try IrodoriVoiceAssetStore.streamHash(candidate.voice, maximum: 256 * 1024 * 1024)
        let parameters = await backend.generation()
        model.confirmationText = "確認だけを変えます。"; model.audition(); try await wait { !model.busy }; model.stopAudio()
        let text = await backend.lastAuditionText(); XCTAssertEqual(text, "確認だけを変えます。")
        let after = await backend.generation(); XCTAssertEqual(after, parameters); XCTAssertEqual(model.sampleText, "生成に使う文章。")
        XCTAssertEqual(model.candidate?.directory, candidate.directory); XCTAssertEqual(try IrodoriVoiceAssetStore.streamHash(candidate.voice, maximum: 256 * 1024 * 1024), hash)
        XCTAssertEqual(model.newDraft().confirmationText, model.confirmationText)
    }
    @MainActor func testClarityRenameRejectsEmptyMissingAndClosedWithoutSilentSuccess() async throws {
        let fixture = try Fixture(backend: Backend()); defer { fixture.cleanup() }; let model = fixture.viewModel
        XCTAssertFalse(model.rename(id: UUID().uuidString.lowercased(), to: "  ")); XCTAssertFalse(model.status.isEmpty)
        XCTAssertFalse(model.rename(id: UUID().uuidString.lowercased(), to: "存在しない声")); XCTAssertFalse(model.status.isEmpty)
        model.close(); XCTAssertFalse(model.rename(id: UUID().uuidString.lowercased(), to: "保存しない"))
        XCTAssertEqual(fixture.realm.objects(RealmIrodoriVoiceAsset.self).count, 0)
    }
}
#endif

#if targetEnvironment(simulator)
extension IrodoriVoiceRegistrationTest {
    @MainActor func testRefinementRegisterAndRepeatedZIPViaFileEntryNeverSelectOrLeaveCandidate() async throws {
        let fixture = try Fixture(backend: Backend()); defer { fixture.cleanup() }
        let model = fixture.viewModel; model.activate(); try await wait { model.capabilities != nil }
        let speaker = try XCTUnwrap(fixture.realm.objects(RealmSpeakerSetting.self).first)
        let old = speaker.voiceIdentifier
        model.prepare(); try await wait { !model.busy }; model.stopAudio()
        let directory = try XCTUnwrap(model.candidate?.directory)
        model.name = ""; XCTAssertFalse(model.canRegister); model.adopt(); XCTAssertNotNil(model.candidate)
        model.name = "Repeated ZIP"; XCTAssertTrue(model.canRegister); model.adopt(); try await wait { !model.busy }
        let first = try XCTUnwrap(model.lastRegisteredID)
        try await wait { model.rows.contains {$0.id == first} }; fixture.realm.refresh()
        XCTAssertEqual(speaker.voiceIdentifier, old); XCTAssertNil(model.candidate); XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        let output = try fixture.store.exportVoice(realm: fixture.realm, voiceID: first, includeOriginal: true)
        defer { try? FileManager.default.removeItem(at: output.directory) }
        let priorAudio = fixture.root.appendingPathComponent("prior.wav")
        try IrodoriRuntime.referenceWav([Float](repeating:0.1,count:4800),rate:48000).write(to:priorAudio)
        model.inspectMedia(source:priorAudio);try await wait {!model.busy};XCTAssertNotNil(model.media)
        let mediaFolder = try XCTUnwrap(model.media?.directory)
        model.inspectMedia(source: output.archive); try await wait { !model.busy }
        XCTAssertFalse(FileManager.default.fileExists(atPath:mediaFolder.path))
        let second = try XCTUnwrap(model.lastRegisteredID); XCTAssertNotEqual(first, second)
        try await wait { model.rows.contains {$0.id == second} }; XCTAssertNil(model.media); XCTAssertNil(model.candidate)
        fixture.realm.refresh(); XCTAssertEqual(fixture.realm.objects(RealmIrodoriVoiceAsset.self).count, 2); XCTAssertEqual(speaker.voiceIdentifier, old)
        model.choose(try XCTUnwrap(model.rows.first {$0.id == second})); XCTAssertEqual(speaker.voiceIdentifier, second)
        let invalid = fixture.root.appendingPathComponent("invalid." + IrodoriVoiceAssetStore.archiveExtension); try Data("invalid".utf8).write(to: invalid)
        model.inspectMedia(source: invalid); try await wait {!model.busy}; XCTAssertEqual(model.lastRegisteredID, second)
        fixture.realm.refresh(); XCTAssertEqual(fixture.realm.objects(RealmIrodoriVoiceAsset.self).count,2)
    }
    @MainActor func testRefinementLibraryObservesExternalRenameDeletionAndSpeakerChoiceWithoutRefreshButton() async throws {
        let fixture = try Fixture(backend: Backend()); defer { fixture.cleanup() }
        let model = fixture.viewModel; model.activate(); try await wait {model.capabilities != nil}
        model.prepare(); try await wait {!model.busy}; model.adopt(); try await wait {!model.busy}
        let id = try XCTUnwrap(model.lastRegisteredID); try await wait {model.rows.contains {$0.id == id}}
        try fixture.store.rename(realm: fixture.realm,id: id,displayName: "Externally renamed")
        try await wait {model.rows.contains {$0.id == id && $0.name == "Externally renamed"}}
        try fixture.store.assign(realm: fixture.realm,speakerID: "fixture",assetID: id)
        try await wait {model.selectedID == id && model.usedVoiceIDs.contains(id)}
        let speaker = try XCTUnwrap(fixture.realm.object(ofType: RealmSpeakerSetting.self, forPrimaryKey: "fixture"))
        try fixture.realm.write {speaker.voiceIdentifier = "irodori"}; try await wait {model.selectedID == "irodori"}
        try fixture.store.permanentlyDelete(realm: fixture.realm,id: id); try await wait {!model.rows.contains {$0.id == id}}
        model.close()
    }
    @MainActor func testRefinementEmptyFieldsAndTemporaryLifetimeCleanup() async throws {
        let fixture = try Fixture(backend: Backend()); defer {fixture.cleanup()}
        let model = fixture.viewModel; model.activate(); try await wait {model.capabilities != nil}
        XCTAssertTrue(model.canGenerate); model.sampleText = ""; XCTAssertFalse(model.canGenerate)
        model.sampleText = String(repeating:"文",count:81); XCTAssertFalse(model.canGenerate)
        model.sampleText = "窓のそばに読みかけの本があります。"; model.prepare(); try await wait {!model.busy}; model.stopAudio()
        let folder = try XCTUnwrap(model.candidate?.directory)
        model.confirmationText = ""; XCTAssertFalse(model.canConfirm); model.audition(); XCTAssertFalse(model.busy)
        model.name = "　"; XCTAssertFalse(model.canRegister)
        model.close(); XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path)); XCTAssertTrue(fixture.realm.objects(RealmIrodoriVoiceAsset.self).isEmpty)
    }
}
#endif

#if targetEnvironment(simulator)
extension IrodoriVoiceRegistrationTest {
    @MainActor func testRefinementPreviousProcessCleanupOnlyRemovesOwnedDraftPrefixes() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root,withIntermediateDirectories: true); defer {try? FileManager.default.removeItem(at:root)}
        for name in ["IrodoriVoiceCandidate-abandoned","IrodoriMedia-abandoned","RegisteredVoiceAssets","unrelated"] {
            let folder = root.appendingPathComponent(name);try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
            try Data("fixture".utf8).write(to:folder.appendingPathComponent("keep.gguf"))
        }
        IrodoriVoiceRegistrationModel.removeAbandonedDrafts(in:root)
        XCTAssertFalse(FileManager.default.fileExists(atPath:root.appendingPathComponent("IrodoriVoiceCandidate-abandoned").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath:root.appendingPathComponent("IrodoriMedia-abandoned").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath:root.appendingPathComponent("RegisteredVoiceAssets/keep.gguf").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath:root.appendingPathComponent("unrelated/keep.gguf").path))
    }
}
#endif

#if targetEnvironment(simulator)
extension IrodoriVoiceRegistrationTest {
    @MainActor func testControlsDeletionChecksLateReferencesNativeLeaseAndAlreadyDeleted() async throws {
        let fixture = try Fixture(backend: Backend()); defer {fixture.cleanup()}
        let model = fixture.viewModel;model.activate();try await wait {model.capabilities != nil}
        model.prepare();try await wait {!model.busy};model.stopAudio();model.adopt();try await wait {!model.busy}
        let id = try XCTUnwrap(model.lastRegisteredID);try await wait {model.rows.contains {$0.id == id}}
        let row = try XCTUnwrap(model.rows.first {$0.id == id});XCTAssertTrue(model.canDelete(row))
        var lease = try fixture.store.beginUse(id);XCTAssertFalse(model.canDelete(row));XCTAssertFalse(model.permanentlyDelete(row))
        XCTAssertNotNil(fixture.realm.object(ofType:RealmIrodoriVoiceAsset.self,forPrimaryKey:id));withExtendedLifetime(lease) {};lease=nil
        XCTAssertTrue(model.canDelete(row))
        // A reference added after opening confirmation still blocks the final store operation.
        try fixture.store.assign(realm:fixture.realm,speakerID:"fixture",assetID:id)
        XCTAssertFalse(model.permanentlyDelete(row));XCTAssertNotNil(fixture.realm.object(ofType:RealmIrodoriVoiceAsset.self,forPrimaryKey:id))
        try await wait {model.usedVoiceIDs.contains(id)};XCTAssertFalse(model.canDelete(row))
        let speaker=try XCTUnwrap(fixture.realm.object(ofType:RealmSpeakerSetting.self,forPrimaryKey:"fixture"))
        try fixture.realm.write {speaker.voiceIdentifier="irodori"};try await wait {!model.usedVoiceIDs.contains(id)}
        XCTAssertTrue(model.canDelete(row));XCTAssertTrue(model.permanentlyDelete(row));try await wait {!model.rows.contains {$0.id == id}}
        XCTAssertFalse(model.canDelete(row));XCTAssertFalse(model.permanentlyDelete(row))
    }
}
#endif

#if targetEnvironment(simulator)
extension IrodoriVoiceRegistrationTest {
    @MainActor func testVoiceCreatesIndependentSpeakersAndManagementNeverSelects() async throws {
        let f = try Fixture(backend: Backend()); defer { f.cleanup() }
        let m = f.viewModel; m.activate(); try await wait { m.capabilities != nil }
        m.prepare(); try await wait { !m.busy }; m.stopAudio(); m.adopt(); try await wait { !m.busy }
        let id = try XCTUnwrap(m.lastRegisteredID); try await wait { m.rows.contains { $0.id == id } }
        let row = try XCTUnwrap(m.rows.first { $0.id == id })
        let old = try XCTUnwrap(f.realm.object(ofType: RealmSpeakerSetting.self, forPrimaryKey: "fixture"))
        // Use a separate standard voice: new settings inherit its rate, not the
        // existing individual setting's rate or other voice parameters.
        let standardRate: Float = 0.71, existingRate: Float = 0.93, editedRate: Float = 0.64
        let standard = RealmSpeakerSetting(); standard.name = "independent-standard"
        standard.rate = standardRate; standard.pitch = 1.4; standard.volume = 0.6
        let global = RealmGlobalState(); global.defaultSpeakerID = standard.name
        let novel = RealmNovel(); novel.novelID = "unchanged-novel"; novel.defaultSpeakerID = old.name
        let person = RealmManualDialoguePerson(); person.id = "unchanged-person"; person.novelID = novel.novelID; person.speakerID = old.name
        var assignment=ManualDialogueAssignment(); assignment.id = "unchanged-assignment"; assignment.chapterNumber=1; assignment.length=1; assignment.novelID = novel.novelID; assignment.kind = "speaker"; assignment.speakerID = old.name
        try f.realm.write { old.rate = existingRate; old.pitch = 1.7; f.realm.add(standard); f.realm.add(global); f.realm.add(novel); f.realm.add(person); try FixtureDialogue.insert(assignment,in:f.realm) }
        let previousVoice = old.voiceIdentifier
        let config = f.realm.configuration
        let manager = IrodoriVoiceRegistrationModel(speakerID: nil, backend: Backend(), store: f.store, realmProvider: { try Realm(configuration: config) })
        defer { manager.close() }; manager.activate(); try await wait { manager.rows.contains { $0.id == id } }
        XCTAssertFalse(manager.isSelectionMode); manager.choose(row); XCTAssertEqual(old.voiceIdentifier, previousVoice)
        let token = UUID(), first = try XCTUnwrap(manager.createSpeaker(row, displayName: "  新しい話者  ", requestID: token))
        XCTAssertNotNil(UUID(uuidString: first)); XCTAssertNotEqual(first, "新しい話者")
        XCTAssertEqual(manager.createSpeaker(row, displayName: "連打", requestID: token), first)
        f.realm.refresh(); let created = try XCTUnwrap(f.realm.object(ofType: RealmSpeakerSetting.self, forPrimaryKey: first))
        XCTAssertEqual(created.displayTitle, "新しい話者"); XCTAssertEqual(created.type, "IRODORI"); XCTAssertEqual(created.voiceIdentifier, id)
        let ordinary = RealmSpeakerSetting()
        XCTAssertNotEqual(standardRate, ordinary.rate); XCTAssertNotEqual(standardRate, existingRate)
        XCTAssertEqual(created.rate, standardRate); XCTAssertEqual(created.pitch, ordinary.pitch)
        XCTAssertEqual(created.volume, ordinary.volume); XCTAssertEqual(created.irodoriFallbackVoiceIdentifier, ordinary.irodoriFallbackVoiceIdentifier)
        XCTAssertEqual(old.voiceIdentifier, previousVoice); XCTAssertEqual(old.rate, existingRate); XCTAssertEqual(old.pitch, 1.7)
        // Editing the created setting must not change the standard or existing
        // individual setting, nor affect the next independent creation.
        try f.realm.write { created.rate = editedRate }
        XCTAssertNil(manager.createSpeaker(row, displayName: " ", requestID: UUID()))
        XCTAssertNil(manager.createSpeaker(row, displayName: "新しい話者", requestID: UUID()))
        let second = try XCTUnwrap(manager.createSpeaker(row, displayName: "速さ違いの話者", requestID: UUID()))
        XCTAssertNotEqual(first, second); XCTAssertEqual(manager.speakerReferences[id]?.count, 2)
        XCTAssertTrue(RealmSpeakerSetting.selectionLabels(realm: f.realm).keys.contains(first))
        XCTAssertEqual(person.speakerID, old.name); XCTAssertEqual(assignment.speakerID, old.name)
        XCTAssertEqual(novel.defaultSpeakerID, old.name); XCTAssertEqual(global.defaultSpeakerID, standard.name)
        let secondRecord = try XCTUnwrap(f.realm.object(ofType: RealmSpeakerSetting.self, forPrimaryKey: second))
        XCTAssertEqual(secondRecord.rate, standardRate); XCTAssertEqual(created.rate, editedRate)
        XCTAssertEqual(standard.rate, standardRate); XCTAssertEqual(standard.pitch, 1.4); XCTAssertEqual(standard.volume, 0.6)
        XCTAssertEqual(old.rate, existingRate); XCTAssertEqual(old.pitch, 1.7); XCTAssertEqual(old.voiceIdentifier, previousVoice)
        try f.realm.write { created.displayName = "同期で変わった名前"; secondRecord.isDeleted = true }
        try await wait { manager.speakerReferences[id]?.count == 1 && manager.speakerReferences[id]?.first?.name == "同期で変わった名前" }
    }
    @MainActor func testSpeakerCreationRechecksDeletedAssetAndMissingFile() async throws {
        let f = try Fixture(backend: Backend()); defer { f.cleanup() }
        let m=f.viewModel; m.activate(); try await wait {m.capabilities != nil}; m.prepare(); try await wait {!m.busy}; m.stopAudio(); m.adopt(); try await wait {!m.busy}
        let id=try XCTUnwrap(m.lastRegisteredID); try await wait {m.rows.contains {$0.id==id}}
        let asset=try XCTUnwrap(f.realm.object(ofType:RealmIrodoriVoiceAsset.self,forPrimaryKey:id))
        let file=try XCTUnwrap(asset.voiceFile?.filePath); let data=try Data(contentsOf:file)
        try FileManager.default.removeItem(at:file)
        XCTAssertThrowsError(try f.store.createSpeaker(realm:f.realm,assetID:id,displayName:"missing"))
        try data.write(to:file)
        try f.store.permanentlyDelete(realm:f.realm,id:id)
        XCTAssertThrowsError(try f.store.createSpeaker(realm:f.realm,assetID:id,displayName:"deleted"))
        XCTAssertEqual(f.realm.objects(RealmSpeakerSetting.self).count,1)
    }
    @MainActor private final class AuditionOperation: SpeakerAuditionOperating {
        var starts=0, stops=0; let complete:()->Void
        init(_ complete:@escaping()->Void) {self.complete=complete}
        func start(){starts+=1}; func stop(){stops+=1}
    }
    @MainActor func testAuditionImmediateStopOtherRowsAndStaleCompletionAllEngines() async throws {
        for engine in ["AVSpeechSynthesizer","IRODORI","VOICEVOX"] {
            var operations:[AuditionOperation]=[]; var starts=0
            let session=SpeakerAuditionSession(factory:{_,_,done in let op=AuditionOperation(done);operations.append(op);return op},beforeStart:{starts+=1})
            let record=RealmSpeakerSetting(); record.type=engine; let voice=SpeakerSetting(from:record)
            session.toggle(id:"a",voice:voice,text:"試聴"); XCTAssertEqual(session.activeID,"a")
            let a=UIButton(),b=UIButton(); SpeakerAuditionAppearance.configure(a,id:"a",activeID:session.activeID,name:"A");SpeakerAuditionAppearance.configure(b,id:"b",activeID:session.activeID,name:"B")
            XCTAssertTrue(a.isEnabled);XCTAssertFalse(b.isEnabled);XCTAssertEqual(a.accessibilityLabel,SpeakerAuditionAppearance.label(active:true,name:"A"))
            session.toggle(id:"b",voice:voice,text:"重複禁止");XCTAssertEqual(session.activeID,"a")
            session.toggle(id:"a",voice:voice,text:"取消");XCTAssertNil(session.activeID)
            try await Task.sleep(nanoseconds:20_000_000);XCTAssertEqual(starts,0);XCTAssertTrue(operations.isEmpty)
            session.toggle(id:"a",voice:voice,text:"開始");try await Task.sleep(nanoseconds:20_000_000)
            XCTAssertEqual(operations.count,1);XCTAssertEqual(operations[0].starts,1)
            session.stop();XCTAssertEqual(operations[0].stops,1)
            session.toggle(id:"b",voice:voice,text:"次");try await Task.sleep(nanoseconds:20_000_000)
            operations[0].complete();XCTAssertEqual(session.activeID,"b","Old completion must not reset new preview")
            operations[1].complete();XCTAssertNil(session.activeID)
            session.toggle(id:"c",voice:voice,text:"画面退出");session.stop();try await Task.sleep(nanoseconds:20_000_000)
            XCTAssertEqual(operations.count,2)
        }
    }
    @MainActor func testReferenceVoicePreviewOffersImmediateCancelWhilePreparing() async throws {
        let f=try Fixture(backend:Backend(delay:200_000_000));defer {f.cleanup()}
        let m=f.viewModel;m.activate();try await wait {m.capabilities != nil};m.prepare();try await wait {!m.busy};m.stopAudio();m.adopt();try await wait {!m.busy}
        let id=try XCTUnwrap(m.lastRegisteredID);try await wait {m.rows.contains {$0.id==id}}
        let row=try XCTUnwrap(m.rows.first {$0.id==id});m.toggleAudition(row)
        XCTAssertTrue(m.isAuditionActive(row));XCTAssertTrue(m.canAudition(row))
        XCTAssertTrue(m.filteredVoices("一致しない検索").contains {$0.id==id})
        m.toggleAudition(row);XCTAssertFalse(m.isAuditionActive(row));try await wait {!m.busy};XCTAssertFalse(m.playing)
    }
}
#endif

#if targetEnvironment(simulator)
extension IrodoriVoiceRegistrationTest {
    @MainActor func testLivePreviewErrorCompletionAndCancellationSuppressStaleDelegate() async throws {
        for type in ["AVSpeechSynthesizer", "IRODORI", "VOICEVOX"] {
            var finishes = 0
            let op = LiveSpeakerAuditionOperation(voice: SpeakerSetting(type: type), text: "試聴", complete: { finishes += 1 })
            // Exercise the production delegate terminal path without invoking a model/native engine.
            op.interruptSpeak(reason: "isolated synthesis failure")
            try await Task.sleep(nanoseconds: 20_000_000)
            XCTAssertEqual(finishes, 1)
            op.finishSpeak(isCancel: false, speechString: "試聴")
            op.interruptSpeak(reason: "duplicate failure")
            try await Task.sleep(nanoseconds: 20_000_000)
            XCTAssertEqual(finishes, 1)
            let cancelled = LiveSpeakerAuditionOperation(voice: SpeakerSetting(type: type), text: "試聴", complete: { finishes += 1 })
            cancelled.stop()
            cancelled.interruptSpeak(reason: "late cancelled failure")
            cancelled.finishSpeak(isCancel: true, speechString: "試聴")
            try await Task.sleep(nanoseconds: 20_000_000)
            XCTAssertEqual(finishes, 1)
        }
    }
    @MainActor func testReferenceVoicePreviewFailureRestoresRowAction() async throws {
        let f = try Fixture(backend: Backend(auditionFails: true)); defer { f.cleanup() }
        let m = f.viewModel; m.activate(); try await wait { m.capabilities != nil }
        m.prepare(); try await wait { !m.busy }; m.stopAudio(); m.adopt(); try await wait { !m.busy }
        let id = try XCTUnwrap(m.lastRegisteredID); try await wait { m.rows.contains { $0.id == id } }
        let row = try XCTUnwrap(m.rows.first { $0.id == id })
        m.toggleAudition(row); XCTAssertTrue(m.isAuditionActive(row))
        try await wait { !m.busy }
        XCTAssertFalse(m.playing); XCTAssertFalse(m.isAuditionActive(row)); XCTAssertTrue(m.canAudition(row)); XCTAssertNotNil(m.libraryError)
    }
}
#endif

#if targetEnvironment(simulator)
extension IrodoriVoiceRegistrationTest {
    @MainActor private func batchRows(_ count: Int, fixture f: Fixture) throws -> [IrodoriVoiceAssetRow] {
        try (0..<count).map { index in
            let url=f.root.appendingPathComponent("batch-\(index).gguf")
            try IrodoriVoiceRegistrationUITestFixture.gguf(voice:true,sample:UInt32(index)).write(to:url)
            let id=try f.store.create(realm:f.realm,displayName:"Voice \(index)",voice:url)
            return .init(id:id,name:"Voice \(index)",state:.ready)
        }
    }
    @MainActor func testBatchSpeaker66UsualDefaultsAndIdempotentRetryWithoutSelecting() async throws {
        let f=try Fixture(backend:Backend());defer {f.cleanup()}
        let rows=try batchRows(66,fixture:f),m=f.viewModel;m.activate();try await wait {m.capabilities != nil}
        let old=try XCTUnwrap(f.realm.object(ofType:RealmSpeakerSetting.self,forPrimaryKey:"fixture")),previous=old.voiceIdentifier
        let request=UUID(),jobs=rows.map {($0,$0.name)}
        m.createBatchSpeakers(jobs,requestID:request)
        for _ in 0..<2000 {if !m.busy {break};try await Task.sleep(nanoseconds:10_000_000)}
        XCTAssertFalse(m.busy);XCTAssertEqual(m.batchResults.count,66);XCTAssertTrue(m.batchResults.allSatisfy {$0.speakerID != nil})
        let created=Set(m.batchResults.compactMap(\.speakerID));XCTAssertEqual(created.count,66)
        m.createBatchSpeakers(jobs,requestID:request);try await wait {!m.busy}
        XCTAssertEqual(Set(m.batchResults.compactMap(\.speakerID)),created);XCTAssertEqual(f.realm.objects(RealmSpeakerSetting.self).count,67)
        for id in created {let record=try XCTUnwrap(f.realm.object(ofType:RealmSpeakerSetting.self,forPrimaryKey:id));XCTAssertNotNil(UUID(uuidString:id));XCTAssertEqual(record.type,"IRODORI");XCTAssertEqual(record.rate,0.5)}
        XCTAssertEqual(old.voiceIdentifier,previous)
    }
    @MainActor func testBatchSpeakerPartialCancelFailureAndRetryKeepsCompletedIDs() async throws {
        let f=try Fixture(backend:Backend());defer {f.cleanup()}
        let rows=try batchRows(3,fixture:f),m=f.viewModel;m.activate();try await wait {m.capabilities != nil}
        let request=UUID(),jobs=[(rows[0],"First"),(rows[1],"First"),(rows[2],"Third")]
        let observer=m.$batchProgress.sink { value in if value=="1 / 3" {m.cancelBatch()} }
        m.createBatchSpeakers(jobs,requestID:request);try await wait {!m.busy}
        withExtendedLifetime(observer) {};observer.cancel()
        XCTAssertEqual(m.batchResults.count,1);let first=try XCTUnwrap(m.batchResults.first?.speakerID)
        m.createBatchSpeakers(jobs,requestID:request);try await wait {!m.busy}
        XCTAssertEqual(m.batchResults.count,3);XCTAssertEqual(m.batchResults.first?.speakerID,first);XCTAssertNil(m.batchResults[1].speakerID);XCTAssertNotNil(m.batchResults[1].error)
        let third=try XCTUnwrap(m.batchResults[2].speakerID)
        m.createBatchSpeakers([(rows[0],"Should not duplicate"),(rows[1],"Second"),(rows[2],"Should not duplicate")],requestID:request);try await wait {!m.busy}
        XCTAssertEqual(m.batchResults[0].speakerID,first);XCTAssertEqual(m.batchResults[2].speakerID,third);XCTAssertTrue(m.batchResults.allSatisfy {$0.speakerID != nil})
        XCTAssertEqual(f.realm.objects(RealmSpeakerSetting.self).count,4)
    }
    private func catalogEntryFixture(id: String = "catalog-fixture") -> [String:Any] {
        ["id":id,"name":"検証用カタログ","description":NSNull(),"image":NSNull(),
         "attributes":["voice_features":"落ち着いた声"],"provenance":["generator":"irodori-tts","model":NSNull()],
         "terms":["status":"pending","license":NSNull()],
         "referenceWav":"voices/test/reference.wav","referenceAudio":["bytes":100,"sha256":String(repeating:"a",count:64)],
         "engines":["irodori-tts":["sha256":String(repeating:"b",count:64),"compatibility":"engines/irodori-tts/test.compatibility.json",
            "archive":["catalogID":id,"internalVoiceID":"11111111-1111-4111-8111-111111111111","url":"engines/irodori-tts/test.novelspeaker-voice+zip","bytes":100,"sha256":String(repeating:"c",count:64),"rightsStatus":"pending"]]]]
    }
    func testRemoteCatalogAcceptsUpTo1000EntriesAndFourMiB() throws {
        let config = try IrodoriRemoteCatalogConfiguration(url: URL(string: "https://example.invalid/catalog.json")!)
        let rows = try (0...1_000).map { i -> [String: Any] in
            var entry = catalogEntryFixture(id: "voice-\(i)")
            entry["description"] = String(repeating: "声", count: 600)
            entry["terms"] = ["status": "approved", "license": "test terms"]
            var engines = try XCTUnwrap(entry["engines"] as? [String: [String: Any]])
            var engine = try XCTUnwrap(engines["irodori-tts"])
            var archive = try XCTUnwrap(engine["archive"] as? [String: Any])
            archive["rightsStatus"] = "approved"
            engine["archive"] = archive
            engines["irodori-tts"] = engine
            entry["engines"] = engines
            return entry
        }
        func manifest(_ voices: [[String: Any]]) throws -> Data {
            try JSONSerialization.data(withJSONObject: [
                "schemaVersion": 1, "publicationStatus": "published", "license": "test terms", "voices": voices
            ])
        }
        var atLimit = try manifest(Array(rows.prefix(1_000)))
        XCTAssertGreaterThan(atLimit.count, 1_048_576)
        atLimit.append(contentsOf: repeatElement(UInt8(0x20), count: 4_194_304 - atLimit.count))
        XCTAssertEqual(try IrodoriRemoteCatalog.parse(atLimit, configuration: config).entries.count, 1_000)
        atLimit.append(0x20)
        XCTAssertThrowsError(try IrodoriRemoteCatalog.parse(atLimit, configuration: config))
        XCTAssertThrowsError(try IrodoriRemoteCatalog.parse(manifest(rows), configuration: config))
    }

    func testCatalogBatchSummaryGroups59VoicesWithoutCombiningDifferentConditions() throws {
        let config = try IrodoriRemoteCatalogConfiguration(url: URL(string: "http://10.0.0.1/catalog.json")!, development: true)
        let entries = try (1...59).map {
            try IrodoriRemoteCatalogEntry.parse(catalogEntryFixture(id: "voice-\($0)"), configuration: config)
        }
        let summary = IrodoriCatalogBatchSummary(entries: entries, addedIDs: ["voice-1", "not-selected"])
        XCTAssertEqual(summary.conditions.count, 1)
        XCTAssertEqual(summary.conditions.first?.voices.count, 59)
        XCTAssertEqual(summary.alreadyAddedCount, 1)
        XCTAssertEqual(summary.archiveBytes, 5900)
        var different = catalogEntryFixture(id: "different")
        different["terms"] = ["status": "pending", "license": NSNull(), "text": "Different terms"]
        let extra = try IrodoriRemoteCatalogEntry.parse(different, configuration: config)
        let mixed = IrodoriCatalogBatchSummary(entries: entries + [extra], addedIDs: [])
        XCTAssertEqual(mixed.conditions.map { $0.voices.count }, [59, 1])
        XCTAssertEqual(mixed.conditions.last?.voices.first?.id, "different")
    }

    func testRemoteCatalogPathsAndDevelopmentAreRestricted() throws {
        let c = try IrodoriRemoteCatalogConfiguration(url:URL(string:"http://172.21.139.109:8877/catalog.json")!,development:true)
        XCTAssertEqual(try c.resolve("voices/test/reference.wav").absoluteString,"http://172.21.139.109:8877/voices/test/reference.wav")
        let sub = try IrodoriRemoteCatalogConfiguration(url:URL(string:"https://example.invalid/catalog/catalog.json")!)
        XCTAssertEqual(try sub.resolve("voices/test.wav").path,"/catalog/voices/test.wav")
        for p in ["../secret","%2e%2e/secret","/secret","//evil.test/x","https://evil.test/x","a\\b","a/%2F../b","a?x=1","a#fragment"] {XCTAssertThrowsError(try c.resolve(p),p)}
        XCTAssertThrowsError(try IrodoriRemoteCatalogConfiguration(url:URL(string:"http://example.invalid/catalog.json")!,development:true))
        XCTAssertThrowsError(try IrodoriRemoteCatalogConfiguration(url:URL(string:"http://172.21.139.109/catalog.json")!))
        XCTAssertThrowsError(try IrodoriRemoteCatalogConfiguration(url:URL(string:"https://user:pass@example.invalid/catalog.json")!))
    }
    func testRemoteCatalogSchemaTermsBoundsAndOptionalMetadata() throws {
        let c=try IrodoriRemoteCatalogConfiguration(url:URL(string:"http://10.0.0.1/catalog.json")!,development:true)
        func payload(_ version:Any=1,_ entries:[[String:Any]]?=nil) throws -> Data {try JSONSerialization.data(withJSONObject:["schemaVersion":version,"publicationStatus":"not-ready","license":NSNull(),"voices":entries ?? [catalogEntryFixture()]])}
        let result=try IrodoriRemoteCatalog.parse(payload(),configuration:c)
        XCTAssertEqual(result.entries.count,1);XCTAssertEqual(result.entries[0].summary,"");XCTAssertEqual(result.entries[0].attributes["voice_features"],"落ち着いた声")
        XCTAssertTrue(result.entries[0].information(configuration:c).isValid)
        var described=catalogEntryFixture();described["description"]="カタログの説明"
        XCTAssertEqual(try IrodoriRemoteCatalogEntry.parse(described,configuration:c).summary,"カタログの説明")
        XCTAssertThrowsError(try IrodoriRemoteCatalog.parse(payload(2),configuration:c))
        XCTAssertThrowsError(try IrodoriRemoteCatalog.parse(payload(true),configuration:c))
        XCTAssertThrowsError(try IrodoriRemoteCatalog.parse(payload(1,[catalogEntryFixture(),catalogEntryFixture()]),configuration:c))
        let prod=try IrodoriRemoteCatalogConfiguration(url:URL(string:"https://example.invalid/catalog.json")!)
        XCTAssertThrowsError(try IrodoriRemoteCatalog.parse(payload(),configuration:prod))
        var malformed=catalogEntryFixture();malformed["referenceWav"]="../private.wav"
        XCTAssertThrowsError(try IrodoriRemoteCatalog.parse(payload(1,[malformed]),configuration:c))
        malformed=catalogEntryFixture();malformed["referenceAudio"]=["bytes":17*1024*1024,"sha256":String(repeating:"a",count:64)]
        XCTAssertThrowsError(try IrodoriRemoteCatalog.parse(payload(1,[malformed]),configuration:c))
        malformed=catalogEntryFixture();malformed["referenceAudio"]=["bytes":100,"sha256":"wrong"]
        XCTAssertThrowsError(try IrodoriRemoteCatalog.parse(payload(1,[malformed]),configuration:c))
    }
    @MainActor func testRemoteCatalogImportIdentityMetadataAndArchiveRoundTripDoNotAdopt() throws {
        let f=try Fixture(backend:Backend());defer{f.cleanup()}
        let voice=f.root.appendingPathComponent("catalog-source.gguf");try IrodoriVoiceRegistrationUITestFixture.gguf(voice:true).write(to:voice)
        let original=try f.store.create(realm:f.realm,displayName:"Catalog",voice:voice)
        let row=try XCTUnwrap(f.realm.object(ofType:RealmIrodoriVoiceAsset.self,forPrimaryKey:original))
        let compatibility=try JSONDecoder().decode(IrodoriVoiceCompatibility.self,from:Data(row.compatibilityJSON.utf8))
        let archive=try f.store.exportVoice(realm:f.realm,voiceID:original,includeOriginal:false);defer{try? FileManager.default.removeItem(at:archive.directory)}
        let info=IrodoriCatalogProvenance(version:1,catalogID:"stable-catalog-id",catalogURL:"http://10.0.0.1/catalog.json",internalVoiceID:original,voiceSHA256:row.contentSHA256,entryJSON:"{\"attributes\":{\"voice_role\":\"王\"},\"image\":null,\"terms\":{\"status\":\"pending\"}}")
        let beforeSpeaker=f.realm.object(ofType:RealmSpeakerSetting.self,forPrimaryKey:"fixture")!.voiceIdentifier
        let imported=try f.store.importSharedVoices(realm:f.realm,source:archive.archive,catalogInfo:info,catalogCompatibility:compatibility)
        XCTAssertEqual(imported.count,1);XCTAssertNotEqual(imported[0],original)
        let stored=try XCTUnwrap(f.realm.object(ofType:RealmIrodoriVoiceAsset.self,forPrimaryKey:imported[0]))
        let binding=try JSONDecoder().decode(IrodoriVoiceCompatibility.self,from:Data(stored.compatibilityJSON.utf8))
        XCTAssertEqual(binding.catalogInfo,info);XCTAssertEqual(binding,compatibility)
        XCTAssertEqual(f.realm.object(ofType:RealmSpeakerSetting.self,forPrimaryKey:"fixture")!.voiceIdentifier,beforeSpeaker)
        let out=try f.store.exportVoices(realm:f.realm,voiceIDs:[imported[0]],includeOriginals:false);defer{try? FileManager.default.removeItem(at:out.directory)}
        let roundtrip=try f.store.importSharedVoices(realm:f.realm,source:out.archive)
        let restored=try XCTUnwrap(f.realm.object(ofType:RealmIrodoriVoiceAsset.self,forPrimaryKey:roundtrip[0]))
        XCTAssertEqual(try JSONDecoder().decode(IrodoriVoiceCompatibility.self,from:Data(restored.compatibilityJSON.utf8)).catalogInfo,info)
        let backup=f.root.appendingPathComponent("backup");try f.store.exportArchive(realm:f.realm,destination:backup)
        let manifest=try JSONSerialization.jsonObject(with:Data(contentsOf:backup.appendingPathComponent("manifest.json"))) as! [String:Any]
        XCTAssertTrue((manifest["voices"] as! [[String:Any]]).contains {($0["compatibility"] as? [String:Any])?["catalogInfo"] != nil})
        let count=f.realm.objects(RealmIrodoriVoiceAsset.self).count
        let bad=IrodoriCatalogProvenance(version:1,catalogID:"bad",catalogURL:"http://10.0.0.1/catalog.json",internalVoiceID:original,voiceSHA256:String(repeating:"b",count:64),entryJSON:"{}")
        XCTAssertThrowsError(try f.store.importSharedVoices(realm:f.realm,source:archive.archive,catalogInfo:bad,catalogCompatibility:compatibility))
        XCTAssertEqual(f.realm.objects(RealmIrodoriVoiceAsset.self).count,count)
        var unknown=try JSONSerialization.jsonObject(with:Data(stored.compatibilityJSON.utf8)) as! [String:Any]
        var future=unknown["catalogInfo"] as! [String:Any];future["version"]=999;unknown["catalogInfo"]=future
        let safe=try JSONDecoder().decode(IrodoriVoiceCompatibility.self,from:JSONSerialization.data(withJSONObject:unknown))
        XCTAssertNil(safe.catalogInfo);XCTAssertEqual(safe,compatibility)
    }

    private final class CatalogHTTPFixture: URLProtocol, @unchecked Sendable {
        nonisolated(unsafe) static var body=Data("abc".utf8)
        nonisolated(unsafe) static var status=200
        nonisolated(unsafe) static var delay=0.0
        nonisolated(unsafe) static var declaredLength:Int?
        nonisolated(unsafe) static var responses:[String:Data]=[:]
        nonisolated(unsafe) static var requested:[String]=[]
        private static let requestLock=NSLock()
        private let lock=NSLock();private var stopped=false
        override class func canInit(with request:URLRequest)->Bool {request.url?.host=="10.0.0.1"}
        override class func canonicalRequest(for request:URLRequest)->URLRequest {request}
        override func startLoading() {
            Self.requestLock.lock();Self.requested.append(request.url!.path);let data=Self.responses[request.url!.path] ?? Self.body;Self.requestLock.unlock()
            let code=Self.status
            DispatchQueue.global().asyncAfter(deadline:.now()+Self.delay){[self] in
                lock.lock();let valid = !stopped;lock.unlock();guard valid else{return}
                let response=HTTPURLResponse(url:request.url!,statusCode:code,httpVersion:"HTTP/1.1",headerFields:["Content-Length":String(Self.declaredLength ?? data.count)])!
                client?.urlProtocol(self,didReceive:response,cacheStoragePolicy:.notAllowed);client?.urlProtocol(self,didLoad:data);client?.urlProtocolDidFinishLoading(self)
            }
        }
        override func stopLoading(){lock.lock();stopped=true;lock.unlock()}
    }
    func testRemoteCatalogTransportBoundsHashHTTPAndCancellation() async throws {
        let c=try IrodoriRemoteCatalogConfiguration(url:URL(string:"http://10.0.0.1/catalog.json")!,development:true)
        let client=IrodoriCatalogClient(c,protocolClasses:[CatalogHTTPFixture.self])
        CatalogHTTPFixture.body=Data("abc".utf8);CatalogHTTPFixture.status=200;CatalogHTTPFixture.delay=0
        let value=try await client.data(maximum:3,expectedBytes:3,expectedHash:"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(value,Data("abc".utf8))
        do {_ = try await client.data(maximum:2);XCTFail("size must fail")}catch{}
        do {_ = try await client.data(maximum:3,expectedHash:String(repeating:"a",count:64));XCTFail("hash must fail")}catch{}
        CatalogHTTPFixture.status=503
        do {_ = try await client.data(maximum:3);XCTFail("HTTP must fail")}catch{}
        CatalogHTTPFixture.status=200;CatalogHTTPFixture.delay=0.5
        let task=Task{try await client.data(maximum:3)}
        try await Task.sleep(nanoseconds:30_000_000);task.cancel()
        do {_ = try await task.value;XCTFail("cancel must fail")}catch{}
        CatalogHTTPFixture.delay=0
    }
    @MainActor func testRemoteCatalogCancelledImportDoesNotRegisterOrAdoptAndLateLoadCannotReplaceState() async throws {
        let f=try Fixture(backend:Backend());defer{f.cleanup()}
        let c=try IrodoriRemoteCatalogConfiguration(url:URL(string:"http://10.0.0.1/catalog.json")!,development:true)
        let client=IrodoriCatalogClient(c,protocolClasses:[CatalogHTTPFixture.self])
        let config=f.realm.configuration
        let m=IrodoriRemoteCatalogModel(configuration:c,client:client,store:f.store,realmProvider:{try Realm(configuration:config)})
        CatalogHTTPFixture.body=try JSONSerialization.data(withJSONObject:["schemaVersion":1,"voices":[catalogEntryFixture()]])
        CatalogHTTPFixture.status=200;CatalogHTTPFixture.delay=0.2
        m.load();m.cancel();try await Task.sleep(nanoseconds:350_000_000)
        XCTAssertTrue(m.entries.isEmpty);XCTAssertNil(m.busyID)
        let entry=try IrodoriRemoteCatalogEntry.parse(catalogEntryFixture(),configuration:c)
        XCTAssertTrue(m.canImport(entry))
        let count=f.realm.objects(RealmIrodoriVoiceAsset.self).count
        m.importEntry(entry);m.cancel();try await Task.sleep(nanoseconds:350_000_000)
        XCTAssertEqual(f.realm.objects(RealmIrodoriVoiceAsset.self).count,count)
        XCTAssertEqual(f.realm.object(ofType:RealmSpeakerSetting.self,forPrimaryKey:"fixture")?.voiceIdentifier,"irodori")
        let production=IrodoriRemoteCatalogModel(configuration:try .init(url:URL(string:"https://example.invalid/catalog.json")!),store:f.store,realmProvider:{try Realm(configuration:config)})
        XCTAssertFalse(production.canImport(entry));production.close();m.close();CatalogHTTPFixture.delay=0
    }

    private final class SlowCatalogHTTPServer: @unchecked Sendable {
        let listener: NWListener
        private let queue=DispatchQueue(label:"catalog-slow-fixture")
        private let lock=NSLock()
        private var connections:[NWConnection]=[]
        init() throws {
            let parameters=NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host:"127.0.0.1",port:.any)
            listener=try NWListener(using:parameters)
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else {connection.cancel();return}
                self.lock.lock();self.connections.append(connection);self.lock.unlock()
                connection.start(queue:self.queue)
                connection.receive(minimumIncompleteLength:1,maximumLength:16384){[weak self] data,_,_,_ in
                    guard let self,let data else {connection.cancel();return}
                    let request=String(decoding:data,as:UTF8.self)
                    if request.contains("/ok ") {
                        connection.send(content:Data("HTTP/1.1 200 OK\r\nContent-Length: 6\r\nConnection: close\r\n\r\nabcabc".utf8),isComplete:true,completion:.contentProcessed{_ in})
                    } else {
                        connection.send(content:Data("HTTP/1.1 200 OK\r\nContent-Length: 100\r\nConnection: close\r\n\r\na".utf8),completion:.contentProcessed{_ in
                            if request.contains("/broken ") {connection.cancel()}
                        })
                        if request.contains("/drip ") {
                            for n in 1...30 {self.queue.asyncAfter(deadline:.now()+Double(n)*0.05){
                                guard connection.state != .cancelled else{return}
                                connection.send(content:Data("a".utf8),completion:.contentProcessed{_ in})
                            }}
                        }
                    }
                }
            }
            listener.start(queue:queue)
        }
        func ready() async throws -> UInt16 {
            for _ in 0..<100 {if case .ready = listener.state, let p=listener.port, p.rawValue > 0 {return p.rawValue};try await Task.sleep(nanoseconds:10_000_000)}
            throw URLError(.cannotConnectToHost)
        }
        func stop(){listener.newConnectionHandler=nil;listener.cancel();lock.lock();let all=connections;connections=[];lock.unlock();all.forEach{$0.cancel()}}
    }
    func testCatalogRealLoopbackStallResourceTimeoutDisconnectCancelAndRetry() async throws {
        let server=try SlowCatalogHTTPServer();defer{server.stop()}
        let port=try await server.ready()
        let config=try IrodoriRemoteCatalogConfiguration(url:URL(string:"http://127.0.0.1:\(port)/catalog.json")!,development:true)
        let inactivity=IrodoriCatalogClient(config,requestTimeout:0.2,resourceTimeout:2)
        var start=ProcessInfo.processInfo.systemUptime
        do {_ = try await inactivity.data("stall",maximum:100,expectedBytes:100);XCTFail("stalled body must time out")}
        catch {XCTAssertEqual((error as? URLError)?.code,.timedOut)}
        print("Catalog fixture inactivity elapsed",ProcessInfo.processInfo.systemUptime-start)
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime-start,1.8)
        let resource=IrodoriCatalogClient(config,requestTimeout:2,resourceTimeout:0.35)
        start=ProcessInfo.processInfo.systemUptime
        do {_ = try await resource.data("drip",maximum:100,expectedBytes:100);XCTFail("drip must not bypass resource deadline")}
        catch {XCTAssertEqual((error as? URLError)?.code,.timedOut)}
        print("Catalog fixture resource elapsed",ProcessInfo.processInfo.systemUptime-start)
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime-start,1.8)
        do {_ = try await inactivity.data("broken",maximum:100,expectedBytes:100);XCTFail("partial body must fail")}
        catch {}
        let task=Task{try await inactivity.data("stall",maximum:100,expectedBytes:100)}
        try await Task.sleep(nanoseconds:30_000_000);task.cancel()
        do {_ = try await task.value;XCTFail("cancel must fail")}
        catch {XCTAssertTrue(error is CancellationError || (error as? URLError)?.code == .cancelled)}
        let data=try await inactivity.data("ok",maximum:6,expectedBytes:6)
        XCTAssertEqual(data,Data("abcabc".utf8))
    }

    func testCatalogNameOrderMatchesLibraryAndRemainsIDStableAfterRenameReload() throws {
        let c=try IrodoriRemoteCatalogConfiguration(url:URL(string:"http://10.0.0.1/catalog.json")!,development:true)
        func item(_ id:String,_ name:String)->[String:Any] {
            var raw=catalogEntryFixture(id:id);raw["name"]=name;raw["referenceWav"]="voices/"+id+"/reference.wav";return raw
        }
        func parse(_ rows:[[String:Any]]) throws -> [IrodoriRemoteCatalogEntry] {
            try IrodoriRemoteCatalog.parse(JSONSerialization.data(withJSONObject:["schemaVersion":1,"voices":rows]),configuration:c).entries
        }
        let entries=try parse([item("z","声2"),item("b","声10"),item("a","声10")])
        XCTAssertEqual(entries.map(\.name),["声10","声10","声2"])
        XCTAssertEqual(entries.map(\.id),["a","b","z"])
        XCTAssertEqual(entries.map(\.name),entries.map(\.name).sorted()) // registered list uses name < name
        XCTAssertEqual(try parse([item("a","声10"),item("z","声2"),item("b","声10")]).map(\.id),entries.map(\.id))
        let renamed=try parse([item("z","A"),item("b","声10"),item("a","声10")])
        XCTAssertEqual(renamed.map(\.id),["z","a","b"])
        XCTAssertEqual(renamed.first?.referenceWav,"voices/z/reference.wav")
        XCTAssertEqual(renamed.first?.id,entries.last?.id)
    }

    @MainActor func testCatalogLayoutDoesNotChangeDuringImportPlaybackOrStatus() async throws {
        guard #available(iOS 16, *) else {throw XCTSkip("Catalog UI requires iOS16")}
        func collection(_ view:UIView)->UICollectionView? {
            if let c=view as? UICollectionView{return c}
            for child in view.subviews {if let c=collection(child){return c}};return nil
        }
        for size in [DynamicTypeSize.large, .accessibility3] {
            let c=try IrodoriRemoteCatalogConfiguration(url:URL(string:"http://10.0.0.1/catalog.json")!,development:true)
            let model=IrodoriRemoteCatalogModel(configuration:nil)
            let rows=try (0..<25).map {i -> IrodoriRemoteCatalogEntry in
                var raw=catalogEntryFixture(id:"row-"+String(i));raw["name"]="検証用";return try IrodoriRemoteCatalogEntry.parse(raw,configuration:c)
            }
            let previous=UIApplication.shared.windows.first{$0.isKeyWindow}
            let scene=try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap{$0 as? UIWindowScene}.first)
            let window=UIWindow(windowScene:scene);window.frame=scene.coordinateSpace.bounds
            let host=UIHostingController(rootView:NavigationStack{IrodoriRemoteVoiceCatalogView(model:model)}.environment(\.dynamicTypeSize,size))
            window.rootViewController=host;window.makeKeyAndVisible()
            defer{window.isHidden=true;model.close();previous?.makeKeyAndVisible()}
            try await Task.sleep(nanoseconds:200_000_000)
            model.cancel();model.status="";model.entries=rows
            try await Task.sleep(nanoseconds:250_000_000);host.view.layoutIfNeeded()
            let list=try XCTUnwrap(collection(host.view))
            list.setContentOffset(CGPoint(x:0,y:list.contentSize.height*0.45),animated:false)
            try await Task.sleep(nanoseconds:200_000_000);host.view.layoutIfNeeded()
            let baseline=list.contentSize.height
            if size == .large {XCTAssertLessThan(baseline / CGFloat(rows.count),58,"Short-name catalog rows should remain close to the 52pt registered-voice rows, including section overhead")}
            let offset=list.contentOffset.y
            func shot(_ name:String) {
                let image=UIGraphicsImageRenderer(bounds:window.bounds).image{_ in window.drawHierarchy(in:window.bounds,afterScreenUpdates:true)}
                let a=XCTAttachment(image:image);a.name=name+"-"+String(describing:size);a.lifetime = .keepAlways;add(a)
            }
            func stable(_ phase:String) async throws {
                try await Task.sleep(nanoseconds:150_000_000);host.view.layoutIfNeeded()
                print("CatalogGeometry",size,phase,"height",baseline,list.contentSize.height,"offset",offset,list.contentOffset.y)
                shot(phase)
                XCTAssertEqual(list.contentSize.height,baseline,accuracy:2,"content height changed: "+phase)
                XCTAssertEqual(list.contentOffset.y,offset,accuracy:2,"scroll offset changed: "+phase)
            }
            shot("before")
            model.busyID=rows[12].id;model.progress=0.4
            try await stable("import-preparing")
            model.busyID=nil;model.addedIDs.insert(rows[12].id);model.status=NSLocalizedString("IrodoriCatalog_Imported",comment:"")
            try await stable("imported-status")
            model.batchResults[rows[12].id]="取得しました"
            try await stable("row-result-success")
            model.batchResults[rows[12].id]="通信に失敗しました。長いエラーの説明と再試行の案内が含まれます。"
            try await stable("row-result-failure")
            model.busyID=rows[12].id;model.auditionID=rows[12].id
            try await stable("preview-preparing")
            model.busyID=nil;model.status=""
            try await stable("preview-playing")
            model.auditionID=rows[13].id
            try await stable("another-preview")
            model.auditionID=nil
            try await stable("preview-stopped-or-ended")
            model.status="通信に失敗しました。もう一度試してください。"
            try await stable("failure-status")
        }
    }

}
#endif

#if targetEnvironment(simulator)
extension IrodoriVoiceRegistrationTest {
    @MainActor func testCatalogBatchFailuresContinueCancelAndRetryWithoutRegistration()async throws {
        let f=try Fixture(backend:Backend());defer{f.cleanup();CatalogHTTPFixture.responses=[:];CatalogHTTPFixture.delay=0;CatalogHTTPFixture.requested=[]}
        let c=try IrodoriRemoteCatalogConfiguration(url:URL(string:"http://10.0.0.1/catalog.json")!,development:true),config=f.realm.configuration
        let m=IrodoriRemoteCatalogModel(configuration:c,client:IrodoriCatalogClient(c,protocolClasses:[CatalogHTTPFixture.self]),store:f.store,realmProvider:{try Realm(configuration:config)})
        let entries=try ["first","second"].map{try IrodoriRemoteCatalogEntry.parse(catalogEntryFixture(id:$0),configuration:c)}
        CatalogHTTPFixture.body=Data("{}".utf8);CatalogHTTPFixture.status=200;CatalogHTTPFixture.delay=0;CatalogHTTPFixture.responses=[:];CatalogHTTPFixture.requested=[]
        m.importEntries(entries);try await wait{m.busyID==nil}
        XCTAssertEqual(m.batchResults.count,2);XCTAssertEqual(CatalogHTTPFixture.requested.count,2);XCTAssertEqual(m.retryEntries.count,2)
        XCTAssertTrue(f.realm.objects(RealmIrodoriVoiceAsset.self).isEmpty)
        CatalogHTTPFixture.requested=[];CatalogHTTPFixture.delay=0.3
        m.importEntries(entries);try await Task.sleep(nanoseconds:30_000_000);m.cancelImports();try await Task.sleep(nanoseconds:350_000_000)
        XCTAssertEqual(CatalogHTTPFixture.requested.count,1);XCTAssertEqual(m.retryEntries.count,2);XCTAssertTrue(f.realm.objects(RealmIrodoriVoiceAsset.self).isEmpty)
        m.close()
    }
    @MainActor func testBatchDeletionExcludesReferencedVoiceAndPreservesOtherSettings()async throws {
        let f=try Fixture(backend:Backend());defer{f.cleanup()}
        let rows=try batchRows(3,fixture:f),model=f.viewModel;model.activate();try await wait{model.capabilities != nil}
        try f.realm.write{f.realm.object(ofType:RealmSpeakerSetting.self,forPrimaryKey:"fixture")!.voiceIdentifier=rows[0].id}
        model.reload();model.deleteSelected(rows);try await wait{!model.busy}
        XCTAssertEqual(model.deletionResults.count,3);XCTAssertNotNil(f.realm.object(ofType:RealmIrodoriVoiceAsset.self,forPrimaryKey:rows[0].id))
        for row in rows.dropFirst(){XCTAssertTrue(f.realm.object(ofType:RealmIrodoriVoiceAsset.self,forPrimaryKey:row.id)?.isDeleted ?? true)}
        XCTAssertEqual(f.realm.object(ofType:RealmSpeakerSetting.self,forPrimaryKey:"fixture")?.voiceIdentifier,rows[0].id)
    }
}
#endif

#if targetEnvironment(simulator)
extension IrodoriVoiceRegistrationTest {
    @MainActor func testCatalogBatchImportsSequentiallyAndRetrySkipsCompleted()async throws {
        let f=try Fixture(backend:Backend());defer{f.cleanup();CatalogHTTPFixture.responses=[:];CatalogHTTPFixture.delay=0;CatalogHTTPFixture.requested=[]}
        let rows=try batchRows(2,fixture:f),c=try IrodoriRemoteCatalogConfiguration(url:URL(string:"http://10.0.0.1/catalog.json")!,development:true),config=f.realm.configuration
        var entries:[IrodoriRemoteCatalogEntry]=[],payloads:[String:Data]=[:]
        for (index,voice) in rows.enumerated() {
            let record=try XCTUnwrap(f.realm.object(ofType:RealmIrodoriVoiceAsset.self,forPrimaryKey:voice.id)),archive=try f.store.exportVoice(realm:f.realm,voiceID:voice.id,includeOriginal:false)
            defer{try? FileManager.default.removeItem(at:archive.directory)}
            let bytes=try Data(contentsOf:archive.archive),catalogID="sequential-\(index)",compatibility="engines/irodori-tts/\(index).json",archivePath="engines/irodori-tts/\(index).novelspeaker-voice+zip"
            var raw=catalogEntryFixture(id:catalogID),engine=(raw["engines"] as! [String:Any])["irodori-tts"] as! [String:Any],a=engine["archive"] as! [String:Any]
            engine["sha256"]=record.contentSHA256;engine["compatibility"]=compatibility;a["internalVoiceID"]=voice.id;a["url"]=archivePath;a["bytes"]=bytes.count;a["sha256"]=SHA256.hash(data:bytes).map{String(format:"%02x",$0)}.joined();engine["archive"]=a;raw["engines"]=["irodori-tts":engine]
            entries.append(try IrodoriRemoteCatalogEntry.parse(raw,configuration:c));payloads["/"+compatibility]=Data(record.compatibilityJSON.utf8);payloads["/"+archivePath]=bytes
        }
        CatalogHTTPFixture.responses=payloads;CatalogHTTPFixture.status=200;CatalogHTTPFixture.delay=0;CatalogHTTPFixture.requested=[]
        let model=IrodoriRemoteCatalogModel(configuration:c,client:IrodoriCatalogClient(c,protocolClasses:[CatalogHTTPFixture.self]),store:f.store,realmProvider:{try Realm(configuration:config)});model.entries=entries
        var cancelledOnce=false
        let observer=model.$completedImports.sink{value in if !cancelledOnce,value.contains(entries[0].id){cancelledOnce=true;model.cancelImports()}}
        model.importEntries(entries);try await wait{model.busyID==nil}
        observer.cancel();XCTAssertTrue(cancelledOnce);XCTAssertNil(model.batchCompletion);XCTAssertEqual(model.retryEntries.map(\.id),[entries[1].id]);XCTAssertEqual(CatalogHTTPFixture.requested.count,2)
        model.importEntries(model.retryEntries);try await wait{model.busyID==nil}
        XCTAssertEqual(model.completedImports,Set(entries.map(\.id)));XCTAssertTrue(model.retryEntries.isEmpty);XCTAssertEqual(CatalogHTTPFixture.requested.count,4)
        XCTAssertEqual(model.batchCompletion, .init(acquired: 1, failed: 0), "Only the voice acquired by this retry is counted")
        model.dismissBatchCompletion(); XCTAssertNil(model.batchCompletion)

        XCTAssertEqual(CatalogHTTPFixture.requested[0],"/engines/irodori-tts/0.json");XCTAssertEqual(CatalogHTTPFixture.requested[2],"/engines/irodori-tts/1.json")
        f.realm.refresh();XCTAssertEqual(f.realm.objects(RealmIrodoriVoiceAsset.self).count,4);XCTAssertEqual(f.realm.objects(RealmSpeakerSetting.self).count,1)
        CatalogHTTPFixture.responses.removeValue(forKey: "/engines/irodori-tts/1.json")
        model.importEntries(entries); try await wait{model.busyID==nil}
        XCTAssertEqual(model.batchCompletion, .init(acquired: 1, failed: 1))
        XCTAssertEqual(model.retryEntries.map(\.id), [entries[1].id])
        model.importEntries(model.retryEntries); try await wait{model.busyID==nil}
        XCTAssertEqual(model.batchCompletion, .init(acquired: 0, failed: 1))
        model.importEntry(entries[0]); try await wait{model.busyID==nil}
        XCTAssertNil(model.batchCompletion, "Single-row imports do not show the batch result")

        model.close()
    }
}
#endif

#if targetEnvironment(simulator)
extension IrodoriVoiceRegistrationTest {
    @MainActor func testCatalogRemovedVoiceShowsReloadAndReloadDropsStaleRetry() async throws {
        let f=try Fixture(backend:Backend());defer{f.cleanup();CatalogHTTPFixture.responses=[:];CatalogHTTPFixture.delay=0;CatalogHTTPFixture.status=200;CatalogHTTPFixture.declaredLength=nil}
        let c=try IrodoriRemoteCatalogConfiguration(url:URL(string:"http://10.0.0.1/catalog.json")!,development:true),config=f.realm.configuration
        let model=IrodoriRemoteCatalogModel(configuration:c,client:IrodoriCatalogClient(c,protocolClasses:[CatalogHTTPFixture.self]),store:f.store,realmProvider:{try Realm(configuration:config)})
        let removed=try IrodoriRemoteCatalogEntry.parse(catalogEntryFixture(id:"removed"),configuration:c)
        let kept=catalogEntryFixture(id:"kept")
        model.entries=[removed];CatalogHTTPFixture.status=404;CatalogHTTPFixture.delay=0;CatalogHTTPFixture.responses=[:]
        let count=f.realm.objects(RealmIrodoriVoiceAsset.self).count
        model.importEntry(removed);try await wait{model.busyID==nil}
        XCTAssertEqual(f.realm.objects(RealmIrodoriVoiceAsset.self).count,count)
        XCTAssertEqual(model.status,NSLocalizedString("IrodoriCatalog_RemovedReload",comment:""))
        XCTAssertEqual(model.retryEntries.map(\.id),["removed"])
        CatalogHTTPFixture.status=200;CatalogHTTPFixture.body=try JSONSerialization.data(withJSONObject:["schemaVersion":1,"voices":[kept]])
        model.load();try await wait{model.busyID==nil}
        XCTAssertEqual(model.entries.map(\.id),["kept"]);XCTAssertTrue(model.retryEntries.isEmpty)
        XCTAssertTrue(model.batchResults.isEmpty);XCTAssertTrue(model.completedImports.isEmpty);XCTAssertEqual(model.listRevision,1)
        XCTAssertEqual(f.realm.objects(RealmIrodoriVoiceAsset.self).count,count);model.close()
    }
    func testCatalogPartialDownloadAnd404AreRejectedBeforeImport() async throws {
        defer{CatalogHTTPFixture.responses=[:];CatalogHTTPFixture.delay=0;CatalogHTTPFixture.status=200;CatalogHTTPFixture.declaredLength=nil}
        let c=try IrodoriRemoteCatalogConfiguration(url:URL(string:"http://10.0.0.1/catalog.json")!,development:true)
        let client=IrodoriCatalogClient(c,protocolClasses:[CatalogHTTPFixture.self])
        CatalogHTTPFixture.responses=[:];CatalogHTTPFixture.body=Data("a".utf8);CatalogHTTPFixture.status=200;CatalogHTTPFixture.declaredLength=100
        do{_ = try await client.data("partial",maximum:100,expectedBytes:100);XCTFail("partial body accepted")}catch{}
        CatalogHTTPFixture.status=404;CatalogHTTPFixture.declaredLength=nil
        do{_ = try await client.data("removed",maximum:100);XCTFail("404 accepted")}catch IrodoriCatalogError.http(let status){XCTAssertEqual(status,404)}
        CatalogHTTPFixture.status=200;CatalogHTTPFixture.body=Data("abc".utf8)
        let recovered=try await client.data("ok",maximum:3,expectedBytes:3);XCTAssertEqual(recovered,Data("abc".utf8))
    }
}
#endif
