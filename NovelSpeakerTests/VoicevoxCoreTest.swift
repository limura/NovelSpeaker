//
//  VoicevoxCoreTest.swift
//  NovelSpeakerTests
//
//  VOICEVOX_IOS_INTEGRATION.md §7 の最小検証:
//  init_once → open_jtalk → synthesizer → VVMロード → tts("こんにちは") → WAVがRIFFで始まること。
//

import XCTest
import UIKit
@testable import NovelSpeaker

class VoicevoxCoreTest: XCTestCase {

    func testSynthesizeProducesRiffWav() async throws {
        guard let dictPath = Bundle.main.path(forResource: "open_jtalk_dic_utf_8-1.11", ofType: nil) else {
            XCTFail("同梱の open_jtalk_dic_utf_8-1.11 がバンドルに見つかりません")
            return
        }
        guard let vvmPath = VoicevoxTestVoiceModel.path() else {
            throw XCTSkip("テスト用の 0.vvm がありません。scripts/fetch_voicevox_vendor.sh を実行してください")
        }

        let core = VoicevoxCore.shared
        try await core.setUp(dictDirectoryPath: dictPath, voiceModelFilePaths: [vvmPath])

        let styles = await core.styles
        XCTAssertFalse(styles.isEmpty, "0.vvm からスタイルが1つも取れませんでした")
        guard let style = styles.first else { return }

        let wav = try await core.synthesize(text: "こんにちは", styleId: style.styleId)
        XCTAssertGreaterThan(wav.count, 44)
        XCTAssertEqual(wav.prefix(4), Data("RIFF".utf8))
    }
}

final class VoicevoxModelLifetimeTest: XCTestCase {
    private final class GenerationValue: @unchecked Sendable {
        private let lock = NSLock()
        private var value: UInt64?
        func store(_ value: UInt64) { lock.lock(); self.value = value; lock.unlock() }
        func load() -> UInt64? { lock.lock(); defer { lock.unlock() }; return value }
    }

    func testOldModelOwnersCannotReleaseNewSessionOwners() {
        let lifetime = VoicevoxModelLifetime(delay: 1)
        var old: VoicevoxModelUse? = lifetime.beginUse()
        lifetime.invalidateAllUses()
        let current = lifetime.beginUse()
        old = nil
        XCTAssertEqual(lifetime.activeUseCount, 1)
        withExtendedLifetime((old, current)) {}
    }

    func testOverlappingSessionsOnlyReleaseAfterLastOwnerEnds() {
        let lifetime = VoicevoxModelLifetime(delay: 0.05)
        let idle = expectation(description: "last user ended")
        lifetime.setIdleHandler { _ in idle.fulfill() }
        var playback: VoicevoxModelUse? = lifetime.beginUse()
        var generation: VoicevoxModelUse? = lifetime.beginUse()
        XCTAssertEqual(lifetime.activeUseCount, 2)
        playback = nil
        XCTAssertEqual(lifetime.activeUseCount, 1)
        generation = nil
        XCTAssertEqual(lifetime.activeUseCount, 0)
        wait(for: [idle], timeout: 2)
        withExtendedLifetime((playback, generation)) {}
    }

    func testResumeInvalidatesIdleCallbackAlreadyDispatchedToActor() {
        let lifetime = VoicevoxModelLifetime(delay: 0.01)
        let idle = expectation(description: "idle callback queued")
        let idleGeneration = GenerationValue()
        lifetime.setIdleHandler { value in
            idleGeneration.store(value)
            idle.fulfill()
        }
        var use: VoicevoxModelUse? = lifetime.beginUse()
        use = nil
        wait(for: [idle], timeout: 2)
        let oldGeneration = idleGeneration.load()!
        XCTAssertTrue(lifetime.isIdle(generation: oldGeneration))
        let resumed = lifetime.beginUse()
        XCTAssertFalse(lifetime.isIdle(generation: oldGeneration))
        withExtendedLifetime((use, resumed)) {}
    }

    func testWorkInsideSessionDoesNotScheduleUnloadBetweenBlocks() {
        let lifetime = VoicevoxModelLifetime(delay: 0.02)
        let unexpected = expectation(description: "no unload during batch")
        unexpected.isInverted = true
        lifetime.setIdleHandler { _ in unexpected.fulfill() }
        let batch = lifetime.beginUse()
        for _ in 0..<5 {
            autoreleasepool {
                let work = lifetime.beginUse()
                withExtendedLifetime(work) {}
            }
        }
        wait(for: [unexpected], timeout: 0.1)
        XCTAssertEqual(lifetime.activeUseCount, 1)
        lifetime.setIdleHandler { _ in }
        withExtendedLifetime(batch) {}
    }
}

#if !targetEnvironment(macCatalyst) && !os(watchOS)
import AVFoundation
import Darwin

/// 実モデル・実再生を使うため、通常の短い単体テストとは分けて選択実行できる。
@MainActor
final class VoicevoxModelUnloadIntegrationTest: XCTestCase {
    private final class AudibleSpeaker: VoicevoxSpeaker {
        override func Speech(text: String) { performSpeech(text: text) }
    }
    private final class Finished: SpeakRangeDelegate {
        var finished = false
        var cancelled = false
        func willSpeakRange(range: NSRange) {}
        func finishSpeak(isCancel: Bool, speechString: String) {
            finished = true; cancelled = isCancel
        }
    }
    private let body = "静かな朝、町の図書館まで歩きました。窓から柔らかな光が差し込み、机には新しい本が並んでいます。今日は少し長い文章を読み、合成と再生を繰り返した後のメモリ使用量を確かめます。"

    private func prepare() async throws -> UInt32 {
        UserDefaults.standard.set(false, forKey: RealmUtil.UseCloudRealmKey)
        NovelSpeakerUtility.InsertDefaultSettingsIfNeeded()
        let dictionary = try XCTUnwrap(Bundle.main.path(forResource: "open_jtalk_dic_utf_8-1.11", ofType: nil))
        let core = VoicevoxCore.shared
        try await core.setUp(dictDirectoryPath: dictionary, voiceModelFilePaths: [VoicevoxTestVoiceModel.requirePath()])
        core.clearPrefetchCache()
        core.setDiskCacheContext(novelID: nil, chapterNumber: 1)
        // 他の実合成テストが残したロード済みモデルを基準値に混ぜない。
        let existing = await core.modelLifecycleSnapshot()
        if existing.loadedModels > 0 { _ = try await waitForUnload() }
        let styles = await core.styles
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .spokenAudio)
        try session.setActive(true)
        return try XCTUnwrap(styles.first?.styleId)
    }

    private func footprint() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        XCTAssertEqual(result, KERN_SUCCESS)
        return Double(info.phys_footprint) / 1048576
    }

    private func record(_ phase: String) async -> VoicevoxCore.ModelLifecycleSnapshot {
        let state = await VoicevoxCore.shared.modelLifecycleSnapshot()
        print("VOICEVOX_LIFETIME phase=\(phase) footprintMiB=\(footprint()) loads=\(state.loads) unloads=\(state.unloads) loaded=\(state.loadedModels) users=\(state.activeUses) cachedSeconds=\(VoicevoxCore.shared.cachedAudioSecondsForLogging()) generatedBlocks=\(VoicevoxCacheGenerator.shared.progress?.generatedBlockCount ?? -1) generationChapter=\(VoicevoxCacheGenerator.shared.progress?.chapterNumber ?? -1) generationPaused=\(VoicevoxCacheGenerator.shared.progress?.pauseReasonText ?? "none") uptime=\(ProcessInfo.processInfo.systemUptime)")
        return state
    }

    private func waitForUnload() async throws -> VoicevoxCore.ModelLifecycleSnapshot {
        let deadline = Date().addingTimeInterval(120)
        while Date() < deadline {
            let state = await VoicevoxCore.shared.modelLifecycleSnapshot()
            if state.loadedModels == 0 && state.activeUses == 0 { return await record("idle_unloaded") }
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }
        XCTFail("停止後にモデルがアンロードされなかった")
        return await record("unload_timeout")
    }

    private func makeGenerationNovel(style: UInt32) -> String {
        let id = "voicevox-unload-test-" + UUID().uuidString
        RealmUtil.Write { realm in
            let speaker = RealmSpeakerSetting()
            speaker.name = id; speaker.type = "VOICEVOX"; speaker.voiceIdentifier = String(style)
            realm.add(speaker, update: .modified)
            let novel = RealmNovel()
            novel.novelID = id; novel.title = id; novel.defaultSpeakerID = id; novel.type = .UserCreated
            novel.m_lastChapterStoryID = RealmStoryBulk.CreateUniqueID(novelID: id, chapterNumber: 20)
            realm.add(novel, update: .modified)
            for chapter in 1...20 {
                var story = Story()
                story.novelID = id; story.chapterNumber = chapter
                story.content = String(repeating: self.body, count: 4) + "生成の第\(chapter)章です。"
                RealmStoryBulk.SetStoryWith(realm: realm, story: story)
            }
        }
        return id
    }

    private func removeGenerationNovel(_ id: String) {
        VoicevoxCacheGenerator.shared.stop()
        VoicevoxDiskCacheStore.shared.remove(novelID: id)
        VoicevoxCacheGenerationState.shared.setEnabled(false, novelID: id)
        RealmUtil.Write { realm in
            RealmStoryBulk.RemoveAllStoryWith(realm: realm, novelID: id)
            if let novel = RealmNovel.SearchNovelWith(realm: realm, novelID: id) { realm.delete(novel) }
            if let speaker = realm.object(ofType: RealmSpeakerSetting.self, forPrimaryKey: id) { realm.delete(speaker) }
        }
    }

    func testOldPlaybackCannotAdvanceOrReloadAfterSwitchAndResume() async throws {
        let style = try await prepare()
        let core = VoicevoxCore.shared
        final class CountingSpeaker: VoicevoxSpeaker {
            var calls = 0
            override func Speech(text: String) { calls += 1 }
            override func Stop() {} // このテストの完了通知は下で手動配送する。
        }
        let blockSpeaker = StorySpeaker.shared.speaker
        blockSpeaker.StopSpeech()
        let oldDelegate = blockSpeaker.delegate
        let oldStoryID = StorySpeaker.shared.storyID
        let key = "VOICEVOX:\(style)"
        let oldEngine = blockSpeaker.speaker.speakerCache[key]
        let oldLeadMinutes = VoicevoxCacheLead.keepGeneratingBelowMinutes
        VoicevoxCacheLead.keepGeneratingBelowMinutes = 15
        let novelID = makeGenerationNovel(style: style)
        core.setDiskCacheContext(novelID: novelID, chapterNumber: 1)
        StorySpeaker.shared.storyID = RealmStoryBulk.CreateUniqueID(novelID: novelID, chapterNumber: 1)
        let engine = CountingSpeaker(styleId: style)
        blockSpeaker.speaker.speakerCache["VOICEVOX:\(style)"] = engine
        let settings = SpeakerSetting(type: "VOICEVOX", voiceIdentifier: String(style))
        let dialogue = SpeechSectionConfig(startText: "「", endText: "」",
            speakerSetting: SpeakerSetting(pitch: 1.1, type: "VOICEVOX", voiceIdentifier: String(style)))
        blockSpeaker.SetText(content: "最初の文章です。「次の文章です。」最後の文章です。", withMoreSplitTargets: ["。"],
            moreSplitMinimumLetterCount: 12, defaultSpeaker: settings,
            sectionConfigList: [dialogue], waitConfigList: [], speechModArray: [])
        let finished = Finished()
        blockSpeaker.delegate = finished
        defer {
            blockSpeaker.StopSpeech()
            blockSpeaker.delegate = oldDelegate
            StorySpeaker.shared.storyID = oldStoryID
            blockSpeaker.speaker.speakerCache[key] = oldEngine
            VoicevoxCacheLead.keepGeneratingBelowMinutes = oldLeadMinutes
            core.setDiskCacheContext(novelID: nil, chapterNumber: 1)
            removeGenerationNovel(novelID)
        }
        blockSpeaker.StartSpeech()
        let firstDeadline = Date().addingTimeInterval(5)
        while engine.calls < 1 && Date() < firstDeadline { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(engine.calls, 1)
        let oldIndex = blockSpeaker.currentBlockIndex
        try await core.suspendForEngineSwitch()
        try await core.resumeAfterEngineSwitch()
        VoicevoxCacheAutoGeneration.shared.evaluate()
        XCTAssertFalse(VoicevoxCacheGenerator.shared.isRunning, "古い読み上げから自動生成を起動しない")
        XCTAssertEqual(core.scheduler.pendingCount, 0)
        // 切り替え前に鳴らし始めた音声の完了が、再有効化後に遅れて届く場合。
        blockSpeaker.finishSpeak(isCancel: false, speechString: "最初の文章です。")
        XCTAssertFalse(blockSpeaker.isSpeaking)
        XCTAssertEqual(engine.calls, 1)
        XCTAssertEqual(blockSpeaker.currentBlockIndex, oldIndex)
        XCTAssertTrue(finished.cancelled)
        StorySpeaker.shared.finishSpeak(isCancel: true, speechString: "遅れて届いた古い完了通知")
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(blockSpeaker.isSpeaking, "小説読み上げ側の自動再開も抑止する")
        XCTAssertEqual(engine.calls, 1)
        blockSpeaker.StartSpeech()
        let secondDeadline = Date().addingTimeInterval(5)
        while engine.calls < 2 && Date() < secondDeadline { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(engine.calls, 2, "新しく開始した読み上げは受け付ける")
        blockSpeaker.StopSpeech()
        try await core.suspendForEngineSwitch()
        try await core.resumeAfterEngineSwitch()
    }

    func testEngineSwitchDrainsNativeSynthesisAndRejectsStaleWorkUntilExplicitResume() async throws {
        let core = VoicevoxCore.shared
        let style = try await prepare()
        let initial = await record("switch_initial")
        let novelID = makeGenerationNovel(style: style)
        defer { removeGenerationNovel(novelID) }
        let oldSession = core.newSynthesisSession()
        let text = body + "切り替え前の合成です。"
        let baseline = footprint()
        let running = Task { try await core.synthesize(text: text, styleId: style, session: oldSession) }
        let deadline = Date().addingTimeInterval(20)
        while footprint() < baseline + 200 && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let during = footprint()
        XCTAssertGreaterThan(during, baseline + 200, "native合成でメモリを確保している最中に切り替える")
        XCTAssertEqual(core.scheduler.status(key: VoicevoxCore.cacheKey(text: text, styleId: style)), .inFlight)
        XCTAssertTrue(core.schedulePrefetch(blockIndex: 1, text: "取り消す先読みです。", styleId: style, session: oldSession))
        let pendingText = "取り消す事前生成です。"
        let pending = Task {
            try await core.synthesizeForBackgroundFill(text: pendingText, styleId: style,
                novelID: novelID, chapterNumber: 1, isPermanent: true, session: oldSession)
        }
        VoicevoxCacheGenerator.shared.start(novelID: novelID, mode: .manual)
        // actorへ入らずに予約状態を見るので、実行中C呼び出しの完了待ちにならない。
        let queuedDeadline = Date().addingTimeInterval(2)
        while core.scheduler.status(key: VoicevoxCore.cacheKey(text: pendingText, styleId: style)) == .notQueued,
              Date() < queuedDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let switchedAt = Date()
        try await core.suspendForEngineSwitch()
        let elapsed = Date().timeIntervalSince(switchedAt)
        let suspended = await record("switch_suspended")
        print("VOICEVOX_SWITCH elapsedSeconds=\(elapsed) beforeMiB=\(during) afterMiB=\(footprint())")
        XCTAssertLessThan(elapsed, VoicevoxModelLifetime.idleDelay)
        XCTAssertEqual(suspended.loadedModels, 0)
        XCTAssertEqual(suspended.activeUses, 0)
        XCTAssertFalse(core.isAcceptingSynthesisRequests)
        XCTAssertEqual(suspended.loads, initial.loads + 1)
        XCTAssertEqual(suspended.unloads, initial.unloads + 1)
        XCTAssertLessThan(footprint(), during - 150)
        _ = await running.result
        do { try await pending.value; XCTFail("待機中の事前生成は取り消す") }
        catch is CancellationError {} catch { XCTFail("unexpected: \(error)") }
        for _ in 0..<3 {
            XCTAssertFalse(core.schedulePrefetch(blockIndex: 2, text: "停止中の先読みです。", styleId: style))
            do { _ = try await core.synthesize(text: "停止中の発話です。", styleId: style); XCTFail("受付停止中") }
            catch is CancellationError {} catch { XCTFail("unexpected: \(error)") }
            VoicevoxCacheGenerator.shared.start(novelID: novelID, mode: .manual)
            VoicevoxCacheAutoGeneration.shared.evaluate()
            XCTAssertFalse(VoicevoxCacheGenerator.shared.isRunning)
        }
        try await Task.sleep(nanoseconds: 35_000_000_000)
        let stillSuspended = await record("switch_still_suspended")
        XCTAssertEqual(stillSuspended.loads, suspended.loads)
        XCTAssertEqual(stillSuspended.loadedModels, 0)
        try await core.resumeAfterEngineSwitch()
        // 古い生産者が遅れて届いても、新しく受付を開いた世代へ持ち越さない。
        XCTAssertFalse(core.schedulePrefetch(blockIndex: 2, text: "古い先読みです。", styleId: style, session: oldSession))
        do {
            try await core.synthesizeForBackgroundFill(text: "古い生成バッチです。", styleId: style,
                novelID: novelID, chapterNumber: 1, isPermanent: true, session: oldSession)
            XCTFail("古い生成バッチは再開後も拒否する")
        } catch is CancellationError {} catch { XCTFail("unexpected: \(error)") }
        let engine = AudibleSpeaker(styleId: style)
        let finished = Finished()
        engine.delegate = finished
        engine.performSpeech(text: "切り替え後に、もう一度読み上げます。")
        let playbackDeadline = Date().addingTimeInterval(90)
        while !finished.finished && Date() < playbackDeadline { try await Task.sleep(nanoseconds: 200_000_000) }
        XCTAssertTrue(finished.finished)
        XCTAssertFalse(finished.cancelled)
        let resumed = await record("switch_resumed_playback_finished")
        XCTAssertEqual(resumed.loads, suspended.loads + 1)
        XCTAssertEqual(resumed.unloads, suspended.unloads)
        XCTAssertEqual(resumed.loadedModels, 1, "通常終了では30秒の猶予を維持する")
        let idle = try await waitForUnload()
        XCTAssertEqual(idle.unloads, suspended.unloads + 1)
        engine.delegate = nil
    }

    @MainActor func testPlaybackWithPrefetchAndFollowingGenerationUnloadsAfterStopAndResumes() async throws {
        let style = try await prepare()
        let initial = await record("initial")
        // 以前約1GiB残った入力を先に合成。停止後に同じ領域が実際に戻るか測る。
        for cycle in 1...4 {
            _ = try await VoicevoxCore.shared.synthesize(text: body + "計測は第\(cycle)回です。", styleId: style)
        }
        let before = footprint()
        _ = await record("long_warmed")
        let blockSpeaker = StorySpeaker.shared.speaker
        let oldDelegate = blockSpeaker.delegate
        let cacheKey = "VOICEVOX:\(style)"
        let oldEngine = blockSpeaker.speaker.speakerCache[cacheKey]
        let oldLeadMinutes = VoicevoxCacheLead.keepGeneratingBelowMinutes
        VoicevoxCacheLead.keepGeneratingBelowMinutes = 15
        let engine = AudibleSpeaker(styleId: style)
        blockSpeaker.speaker.speakerCache[cacheKey] = engine
        let settings = SpeakerSetting(rate: 0.25, type: "VOICEVOX", voiceIdentifier: String(style))
        let novelID = makeGenerationNovel(style: style)
        // Use the SAME persisted chapter/settings for playback and following generation.
        // Unique paragraphs keep actual work available during the 35-second observation.
        var story = Story()
        story.novelID = novelID; story.chapterNumber = 1
        story.content = (1...120).map { "これは計測用の第\($0)段落です。" + body }.joined()
        RealmUtil.Write { realm in
            RealmStoryBulk.SetStoryWith(realm: realm, story: story)
            RealmNovel.SearchNovelWith(realm: realm, novelID: novelID)?.m_readingChapterStoryID = story.storyID
            realm.object(ofType: RealmSpeakerSetting.self, forPrimaryKey: novelID)?.rate = settings.rate
        }
        let oldStoryID = StorySpeaker.shared.storyID
        StorySpeaker.shared.storyID = story.storyID
        blockSpeaker.SetStory(story: story, withMoreSplitTargets: VoicevoxCacheBlockSource.withMoreSplitTargets,
            moreSplitMinimumLetterCount: VoicevoxCacheBlockSource.moreSplitMinimumLetterCount)
        let targets = VoicevoxCacheBlockSource.synthesisTargets(story: story)
        XCTAssertGreaterThan(targets.count, 1)
        for target in targets {
            let block = blockSpeaker.speechBlockArray[target.blockIndex]
            XCTAssertEqual(block.speechText, target.text)
            XCTAssertEqual(VoicevoxCore.cacheKey(text: block.speechText, styleId: style), target.key)
        }
        let finished = Finished()
        blockSpeaker.delegate = finished
        defer {
            blockSpeaker.StopSpeech()
            StorySpeaker.shared.storyID = oldStoryID
            blockSpeaker.delegate = oldDelegate
            blockSpeaker.speaker.speakerCache[cacheKey] = oldEngine
            VoicevoxCacheLead.keepGeneratingBelowMinutes = oldLeadMinutes
            VoicevoxCore.shared.setDiskCacheContext(novelID: nil, chapterNumber: 1)
            removeGenerationNovel(novelID)
        }
        VoicevoxCore.shared.setDiskCacheContext(novelID: novelID, chapterNumber: 1)
        // followingPlayback requires active playback, its session and current chapter.
        let initialRangeCount = blockSpeaker.willSpeakRangeCallCount
        blockSpeaker.StartSpeech()
        let playbackDeadline = Date().addingTimeInterval(30)
        while blockSpeaker.willSpeakRangeCallCount == initialRangeCount && Date() < playbackDeadline {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertTrue(blockSpeaker.isSpeaking)
        XCTAssertGreaterThan(blockSpeaker.willSpeakRangeCallCount, initialRangeCount)
        XCTAssertEqual(StorySpeaker.shared.storyID, story.storyID)
        let session = try XCTUnwrap(blockSpeaker.speaker.voicevoxSynthesisSession)
        XCTAssertTrue(VoicevoxCore.shared.isSynthesisSessionCurrent(session))
        VoicevoxCacheGenerator.shared.start(novelID: novelID, mode: .followingPlayback)
        let generationDeadline = Date().addingTimeInterval(60)
        while (VoicevoxCacheGenerator.shared.progress?.generatedBlockCount ?? 0) == 0 && Date() < generationDeadline {
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        XCTAssertGreaterThan(VoicevoxCacheGenerator.shared.progress?.generatedBlockCount ?? 0, 0)
        VoicevoxCacheAutoGeneration.shared.evaluate()
        let started = Date()
        var sawPrefetch = false
        repeat {
            try await Task.sleep(nanoseconds: 1_000_000_000)
            sawPrefetch = sawPrefetch || VoicevoxCore.shared.cachedAudioSecondsForLogging() > 0
            let state = await record("playing_and_generating")
            XCTAssertEqual(state.loads, initial.loads + 1)
            XCTAssertEqual(state.unloads, initial.unloads)
            XCTAssertEqual(state.loadedModels, 1)
        } while Date().timeIntervalSince(started) < VoicevoxModelLifetime.idleDelay + 5
        XCTAssertTrue(blockSpeaker.isSpeaking)
        XCTAssertTrue(VoicevoxCacheGenerator.shared.isRunning)
        XCTAssertGreaterThan(VoicevoxCacheGenerator.shared.progress?.generatedBlockCount ?? 0, 0)
        XCTAssertGreaterThan(blockSpeaker.willSpeakRangeCallCount, 0)
        XCTAssertTrue(sawPrefetch, "実際に先読みが完成したこと")
        // 追従生成は一時領域。作成済み(永続領域)だけのsummaryでは数えない。
        let storedBytes = (1...20).reduce(0) {
            $0 + VoicevoxDiskCacheStore.shared.summaryInAnyArea(novelID: novelID, chapterNumber: $1).byteCount
        }
        XCTAssertGreaterThan(storedBytes, 0)
        blockSpeaker.StopSpeech()
        VoicevoxCacheGenerator.shared.stopIfFollowingPlayback(reason: "アンロード統合テスト")
        _ = await record("stopped")
        let unloaded = try await waitForUnload()
        XCTAssertEqual(unloaded.unloads, initial.unloads + 1)
        XCTAssertGreaterThan(VoicevoxCore.shared.cachedAudioSecondsForLogging(), 0, "モデル解放後も先読み音声は残す")
        XCTAssertLessThan(footprint(), before - 200, "長文合成で確保した領域が解放されること")

        VoicevoxCacheLead.keepGeneratingBelowMinutes = 0
        finished.finished = false; finished.cancelled = false
        var resumedStory = Story()
        resumedStory.novelID = novelID; resumedStory.chapterNumber = 2
        resumedStory.content = "モデルを解放した後、もう一度読み上げます。"
        RealmUtil.Write { realm in
            RealmStoryBulk.SetStoryWith(realm: realm, story: resumedStory)
            RealmNovel.SearchNovelWith(realm: realm, novelID: novelID)?.m_readingChapterStoryID = resumedStory.storyID
        }
        StorySpeaker.shared.storyID = resumedStory.storyID
        VoicevoxCore.shared.setDiskCacheContext(novelID: novelID, chapterNumber: 2)
        blockSpeaker.SetStory(story: resumedStory, withMoreSplitTargets: VoicevoxCacheBlockSource.withMoreSplitTargets,
            moreSplitMinimumLetterCount: VoicevoxCacheBlockSource.moreSplitMinimumLetterCount)
        blockSpeaker.StartSpeech()
        let deadline = Date().addingTimeInterval(90)
        while !finished.finished && Date() < deadline { try await Task.sleep(nanoseconds: 200_000_000) }
        XCTAssertTrue(finished.finished); XCTAssertFalse(finished.cancelled)
        let resumed = await record("resumed_and_finished")
        XCTAssertEqual(resumed.loads, initial.loads + 2)
        XCTAssertEqual(resumed.unloads, initial.unloads + 1)
        _ = try await waitForUnload()
    }

    func testManualGenerationKeepsModelAcrossBlocksAndReleasesAfterStop() async throws {
        let style = try await prepare()
        let initial = await record("manual_initial")
        let novelID = makeGenerationNovel(style: style)
        defer { removeGenerationNovel(novelID) }
        VoicevoxCacheGenerator.shared.start(novelID: novelID, mode: .manual)
        let started = Date()
        repeat {
            try await Task.sleep(nanoseconds: 1_000_000_000)
            let state = await record("manual_generating")
            XCTAssertLessThanOrEqual(state.loads, initial.loads + 1)
            XCTAssertEqual(state.unloads, initial.unloads)
        } while Date().timeIntervalSince(started) < VoicevoxModelLifetime.idleDelay + 5
        XCTAssertTrue(VoicevoxCacheGenerator.shared.isRunning)
        XCTAssertGreaterThan(VoicevoxDiskCacheStore.shared.summary(novelID: novelID).byteCount, 0)
        let running = await record("manual_before_stop")
        XCTAssertEqual(running.loads, initial.loads + 1)
        VoicevoxCacheGenerator.shared.stop()
        let idle = try await waitForUnload()
        XCTAssertEqual(idle.unloads, initial.unloads + 1)
        XCTAssertGreaterThan(VoicevoxDiskCacheStore.shared.summary(novelID: novelID).byteCount, 0)
    }
}
#endif

// Actual notification/actor/native initialization path, with no novel, VVM, or user data.
extension VoicevoxCoreTest {
    @MainActor func testBackgroundNotificationDefersRebuildUntilSynthesisBoundary() async throws {
        guard let dict = Bundle.main.path(forResource: "open_jtalk_dic_utf_8-1.11", ofType: nil) else {
            XCTFail("Bundled Open JTalk dictionary missing"); return
        }
        let monitor = VoicevoxPrefetchThrottleMonitor.shared
        monitor.start()
        await Task.yield()
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        let core = VoicevoxCore.shared
        try await core.setUp(dictDirectoryPath: dict, voiceModelFilePaths: [])
        let initial = VoicevoxCore.activeCPUNumThreads
        XCTAssertEqual(initial, 0)
        defer {
            NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        }
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertTrue(monitor.isBackground)
        NotificationCenter.default.post(name: UIDevice.batteryStateDidChangeNotification, object: nil)
        NotificationCenter.default.post(name: Notification.Name.NSProcessInfoPowerStateDidChange, object: nil)
        // Let the former unstructured notification task enter the real actor.
        try await Task.sleep(nanoseconds: 150_000_000)
        _ = await core.modelLifecycleSnapshot()
        XCTAssertEqual(VoicevoxCore.activeCPUNumThreads, initial,
                       "A lifecycle notification alone must not rebuild an unused/non-owner synthesizer")
        await core.applyThreadCountIfNeeded()
        XCTAssertEqual(VoicevoxCore.activeCPUNumThreads, 1,
                       "The next actual synthesis boundary must still apply the background limit")
    }
}

// A bounded 24-unit allocation budget, not host/Simulator memory exhaustion.
final class VoicevoxPreparationOrderingTest: XCTestCase {
    final class Budget: @unchecked Sendable {
        private let lock = NSLock()
        private var resident = true
        private var events: [String] = []
        func release() { lock.lock(); defer { lock.unlock() }; resident = false; events.append("release") }
        func open() throws {
            lock.lock(); defer { lock.unlock() }
            events.append("open")
            if resident { throw NSError(domain: "ControlledAllocationBudget", code: 20) }
        }
        func snapshot() -> [String] { lock.lock(); defer { lock.unlock() }; return events }
    }
    func testPreparationReleasesPreviousEngineBeforeCatalogOpen() async throws {
        let budget = Budget()
        let owner = BufferedModelOwnership { _ in budget.release() }
        _ = try await owner.withEngine(.irodori) { 0 }
        let core = VoicevoxCore(preparationNative: .init(initialize: {}, catalog: { _ in try budget.open(); return [] }), preparationOwnership: owner)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".vvm")
        try Data([1]).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        try await core.setUp(dictDirectoryPath: "fixture", voiceModelFilePaths: [file.path])
        XCTAssertEqual(budget.snapshot(), ["release", "open"])
    }
}

extension VoicevoxPreparationOrderingTest {
    final class CatalogProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var paths: [String] = []
        private var fail = false
        func setFailure(_ value: Bool) { lock.lock(); fail = value; lock.unlock() }
        func open(_ path: String) throws -> [VoicevoxStyle] {
            lock.lock(); defer { lock.unlock() }; paths.append(path)
            if fail { throw NSError(domain: "InjectedOpenFailure", code: 1) }
            return []
        }
        var count: Int { lock.lock(); defer { lock.unlock() }; return paths.count }
    }
    private func fixture() throws -> URL {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".vvm")
        try Data([1]).write(to: file); return file
    }
    private func core(_ probe: CatalogProbe, owner: BufferedModelOwnership? = nil) -> VoicevoxCore {
        VoicevoxCore(preparationNative: .init(initialize: {}, catalog: { try probe.open($0) }),
                     preparationOwnership: owner ?? BufferedModelOwnership { _ in })
    }
    func testRepeatedSetupAndMetadataShareSuccessfulCatalog() async throws {
        let file = try fixture(); defer { try? FileManager.default.removeItem(at: file) }
        let probe = CatalogProbe(), core = core(probe)
        try await core.setUp(dictDirectoryPath: "fixture", voiceModelFilePaths: [file.path])
        try await core.setUp(dictDirectoryPath: "changed dictionary setting", voiceModelFilePaths: [file.path])
        try await core.reloadStyleCatalog(voiceModelFilePaths: [file.path])
        XCTAssertEqual(probe.count, 1)
    }
    func testAddedRemovedReplacedAndExplicitlyInvalidatedModelsReload() async throws {
        let a = try fixture(), b = try fixture()
        defer { try? FileManager.default.removeItem(at: a); try? FileManager.default.removeItem(at: b) }
        let probe = CatalogProbe(), core = core(probe)
        try await core.reloadStyleCatalog(voiceModelFilePaths: [a.path])
        try await core.reloadStyleCatalog(voiceModelFilePaths: [a.path, b.path])
        try await core.reloadStyleCatalog(voiceModelFilePaths: [b.path])
        try Data([2,3]).write(to: b, options: .atomic)
        try await core.reloadStyleCatalog(voiceModelFilePaths: [b.path])
        try await core.reloadStyleCatalog(voiceModelFilePaths: [b.path], force: true)
        XCTAssertEqual(probe.count, 6)
        try await core.reloadStyleCatalog(voiceModelFilePaths: [])
        let styles = await core.styles; XCTAssertTrue(styles.isEmpty)
    }
    func testFailedCatalogIsNotCachedAndRetries() async throws {
        let file = try fixture(); defer { try? FileManager.default.removeItem(at: file) }
        let probe = CatalogProbe(), core = core(probe)
        probe.setFailure(true)
        do { try await core.reloadStyleCatalog(voiceModelFilePaths: [file.path]); XCTFail("must fail") } catch {}
        probe.setFailure(false)
        try await core.reloadStyleCatalog(voiceModelFilePaths: [file.path])
        XCTAssertEqual(probe.count, 2)
    }
    func testConcurrentPreparationRechecksCacheInsideOwnership() async throws {
        let file = try fixture(); defer { try? FileManager.default.removeItem(at: file) }
        let probe = CatalogProbe(), core = core(probe)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<12 { group.addTask { try await core.setUp(dictDirectoryPath: "fixture", voiceModelFilePaths: [file.path]) } }
            try await group.waitForAll()
        }
        XCTAssertEqual(probe.count, 1)
    }
    func testCancelledPreparationNeverOpensCatalog() async throws {
        let file = try fixture(); defer { try? FileManager.default.removeItem(at: file) }
        let probe = CatalogProbe(), core = core(probe)
        let task = Task { withUnsafeCurrentTask { $0?.cancel() }; try await core.setUp(dictDirectoryPath: "fixture", voiceModelFilePaths: [file.path]) }
        do { try await task.value; XCTFail("must cancel") } catch is CancellationError {} catch { XCTFail("unexpected error") }
        XCTAssertEqual(probe.count, 0)
        try await core.reloadStyleCatalog(voiceModelFilePaths: [file.path])
        XCTAssertEqual(probe.count, 1)
    }
    func testCachedMetadataDoesNotEvictIrodori() async throws {
        let file = try fixture(); defer { try? FileManager.default.removeItem(at: file) }
        let probe = CatalogProbe(), budget = Budget()
        let owner = BufferedModelOwnership { _ in budget.release() }
        let core = core(probe, owner: owner)
        try await core.reloadStyleCatalog(voiceModelFilePaths: [file.path])
        _ = try await owner.withEngine(.irodori) { 0 }
        let before = budget.snapshot()
        try await core.reloadStyleCatalog(voiceModelFilePaths: [file.path])
        XCTAssertEqual(budget.snapshot(), before)
        XCTAssertEqual(probe.count, 1)
    }
}

extension VoicevoxPreparationOrderingTest {
    actor Gate {
        private var entered = false
        private var continuation: CheckedContinuation<Void, Never>?
        func wait() async { entered = true; await withCheckedContinuation { continuation = $0 } }
        func isEntered() -> Bool { entered }
        func release() { continuation?.resume(); continuation = nil }
    }
    func testCancellationWhileWaitingForOwnerCannotOpenOrSwitch() async throws {
        let file = try fixture(); defer { try? FileManager.default.removeItem(at: file) }
        let probe = CatalogProbe(), budget = Budget(), gate = Gate()
        let owner = BufferedModelOwnership { _ in budget.release() }
        let blocker = Task { try await owner.withEngine(.irodori) { await gate.wait() } }
        while !(await gate.isEntered()) { await Task.yield() }
        let core = core(probe, owner: owner)
        let preparation = Task { try await core.setUp(dictDirectoryPath: "fixture", voiceModelFilePaths: [file.path]) }
        // Cancel before the current engine yields, even if preparation has not yet enqueued.
        preparation.cancel()
        await gate.release(); try await blocker.value
        do { try await preparation.value; XCTFail("must cancel") } catch is CancellationError {} catch { XCTFail("unexpected error") }
        XCTAssertEqual(probe.count, 0)
        XCTAssertEqual(budget.snapshot(), [])
        try await core.setUp(dictDirectoryPath: "fixture", voiceModelFilePaths: [file.path])
        XCTAssertEqual(budget.snapshot(), ["release"])
        XCTAssertEqual(probe.count, 1)
    }
    func testFailedForcedRefreshRemainsRetryable() async throws {
        let file = try fixture(); defer { try? FileManager.default.removeItem(at: file) }
        let probe = CatalogProbe(), core = core(probe)
        try await core.reloadStyleCatalog(voiceModelFilePaths: [file.path])
        probe.setFailure(true)
        do { try await core.reloadStyleCatalog(voiceModelFilePaths: [file.path], force: true); XCTFail("must fail") } catch {}
        probe.setFailure(false)
        try await core.reloadStyleCatalog(voiceModelFilePaths: [file.path])
        XCTAssertEqual(probe.count, 3)
    }
    func testMissingModelDoesNotPublishSuccessfulCatalog() async throws {
        let file = try fixture()
        let probe = CatalogProbe(), core = core(probe)
        try await core.reloadStyleCatalog(voiceModelFilePaths: [file.path])
        try FileManager.default.removeItem(at: file)
        do { try await core.reloadStyleCatalog(voiceModelFilePaths: [file.path]); XCTFail("must fail") } catch {}
        XCTAssertEqual(probe.count, 1)
        try Data([2]).write(to: file); defer { try? FileManager.default.removeItem(at: file) }
        try await core.reloadStyleCatalog(voiceModelFilePaths: [file.path], force: true)
        XCTAssertEqual(probe.count, 2)
    }
}

extension VoicevoxPreparationOrderingTest {
    func testCatalogWaitsForAsynchronousPreviousEngineRelease() async throws {
        let file = try fixture(); defer { try? FileManager.default.removeItem(at: file) }
        let probe = CatalogProbe(), gate = Gate(), budget = Budget()
        let owner = BufferedModelOwnership { _ in await gate.wait(); budget.release() }
        _ = try await owner.withEngine(.irodori) { 0 }
        let core = core(probe, owner: owner)
        let preparation = Task { try await core.setUp(dictDirectoryPath: "fixture", voiceModelFilePaths: [file.path]) }
        while !(await gate.isEntered()) { await Task.yield() }
        XCTAssertEqual(probe.count, 0)
        await gate.release()
        try await preparation.value
        XCTAssertEqual(budget.snapshot(), ["release"])
        XCTAssertEqual(probe.count, 1)
    }
}

final class IrodoriLockModelOwnershipTest: XCTestCase {
    private actor Unloads {
        private(set) var engines: [BufferedModelOwnership.Engine] = []
        func append(_ engine: BufferedModelOwnership.Engine) { engines.append(engine) }
    }

    func testLockCancellationRetainsModelUntilDifferentEngineTakesOwnership() async throws {
        let unloads = Unloads()
        let lease = BufferedModelOwnership { await unloads.append($0) }
        try await lease.withEngine(.irodori) {}
        do {
            try await lease.withEngine(.irodori) { throw BufferedModelPreservingCancellation() }
            XCTFail("Cancelled foreground work should still report cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        let afterLock = await unloads.engines
        XCTAssertEqual(afterLock, [])
        try await lease.withEngine(.irodori, allowsSwitch: false) {}
        try await lease.withEngine(.voicevox) {}
        let afterSwitch = await unloads.engines
        XCTAssertEqual(afterSwitch, [.irodori])
    }

    func testUntaggedCancellationStillReleasesTheModel() async throws {
        let unloads = Unloads()
        let lease = BufferedModelOwnership { await unloads.append($0) }
        try await lease.withEngine(.irodori) {}
        do {
            try await lease.withEngine(.irodori) { throw CancellationError() }
            XCTFail("The failed operation should throw")
        } catch is CancellationError {}
        let afterCancellation = await unloads.engines
        XCTAssertEqual(afterCancellation, [.irodori])
    }
}

final class IrodoriPlanningSignatureMemoTest: XCTestCase {
    func testRepeatedProgressTicksResolveOnlyOnceThenObserveAssetReplacement() {
        let memo = IrodoriPlanningSignatureMemo()
        var now: TimeInterval = 100
        var checks = 0
        var current = "old"
        var configuration = IrodoriConfiguration()
        configuration.model = "model"
        let key = IrodoriPlanningSignatureMemo.Key(voiceIdentifier: "speaker-a", configuration: configuration)
        func lookup() -> String {
            memo.signature(for: key, now: { now }) { checks += 1; return current }
        }
        for tick in 0..<20 {
            now = 100 + Double(tick) / 10
            XCTAssertEqual(lookup(), "old")
        }
        XCTAssertEqual(checks, 1)
        current = "changed externally"
        now = 104
        XCTAssertEqual(lookup(), current)
        XCTAssertEqual(checks, 2)
        memo.invalidate()
        current = "deleted"
        XCTAssertEqual(lookup(), current)
        XCTAssertEqual(checks, 3)
    }

    func testVoiceModelAndStepChangesNeverReuseTheOldIdentity() {
        let memo = IrodoriPlanningSignatureMemo()
        var config = IrodoriConfiguration()
        config.model = "model-a"
        func lookup(_ voice: String, _ name: String) -> String {
            memo.signature(for: .init(voiceIdentifier: voice, configuration: config), now: { 100 }) { name }
        }
        XCTAssertEqual(lookup("voice-a", "first"), "first")
        XCTAssertEqual(lookup("voice-b", "second"), "second")
        config.model = "model-b"
        XCTAssertEqual(lookup("voice-a", "model changed"), "model changed")
        config.v5Steps += 2
        XCTAssertEqual(lookup("voice-a", "steps changed"), "steps changed")
    }

    func testInvalidationWhileResolvingDoesNotMemoizeTheOldAsset() {
        let memo = IrodoriPlanningSignatureMemo()
        let key = IrodoriPlanningSignatureMemo.Key(voiceIdentifier: nil, configuration: .init())
        XCTAssertEqual(memo.signature(for: key, now: { 100 }) {
            memo.invalidate()
            return "in flight"
        }, "in flight")
        XCTAssertEqual(memo.signature(for: key, now: { 101 }) { "new" }, "new")
    }
}

final class IrodoriBackgroundPrefetchReuseTest: XCTestCase {
    func testGPUOnlyAudioCountsAtLockAndPreventsUnnecessaryCPUReservation() {
        let gpu = VoicevoxDiskCacheStore.key(text: "同じ文。", preparedIrodoriSignature: "same-voice-and-model")
        let cpu = VoicevoxDiskCacheStore.cpuKey(fromGPUKey: gpu)
        var probes: [String] = []
        let bytes = VoicevoxDiskCacheStore.firstIrodoriPrefetchHit(gpuKey: gpu, usesCPU: true, canReuseGPU: true) {
            probes.append($0)
            return $0 == gpu ? 48_044 : nil
        }
        XCTAssertEqual(bytes, 48_044)
        XCTAssertEqual(probes, [cpu, gpu])
    }

    func testReuseDoesNotCrossVoicesModelsOrForegroundRoutes() {
        let gpu = VoicevoxDiskCacheStore.key(text: "同じ文。", preparedIrodoriSignature: "voice-and-model-a")
        let other = VoicevoxDiskCacheStore.key(text: "同じ文。", preparedIrodoriSignature: "voice-or-model-b")
        let cpu = VoicevoxDiskCacheStore.cpuKey(fromGPUKey: gpu)
        XCTAssertNil(VoicevoxDiskCacheStore.firstIrodoriPrefetchHit(gpuKey: gpu, usesCPU: true, canReuseGPU: true) {
            $0 == other ? 48_044 : nil
        })
        XCTAssertNil(VoicevoxDiskCacheStore.firstIrodoriPrefetchHit(gpuKey: gpu, usesCPU: true, canReuseGPU: false) {
            $0 == gpu ? 48_044 : nil
        })
        XCTAssertNil(VoicevoxDiskCacheStore.firstIrodoriPrefetchHit(gpuKey: gpu, usesCPU: false, canReuseGPU: false) {
            $0 == cpu ? 48_044 : nil
        })
        XCTAssertEqual(VoicevoxDiskCacheStore.firstIrodoriPrefetchHit(gpuKey: gpu, usesCPU: true, canReuseGPU: true) {
            $0 == gpu ? 48_044 : 96_044
        }, 96_044)
    }

    func testIndexedGPUAudioIsReadyWithoutLoadingAnAudioFile() throws {
        let provider = VoicevoxAudioProvider()
        let novel = "prefetch-cache-test-" + UUID().uuidString
        let store = VoicevoxDiskCacheStore.shared
        defer { store.remove(novelID: novel) }
        let key = VoicevoxDiskCacheStore.key(text: "読み上げ。", preparedIrodoriSignature: "fixture")
        provider.setDiskCacheContext(novelID: novel, chapterNumber: 1)
        let fakeBytes = Data([0x10, 0x20])
        try store.store(novelID: novel, chapterNumber: 1, key: key, data: fakeBytes,
                        durationSeconds: 12.5, area: .permanent)
        XCTAssertNil(provider.prefetchedDuration(key: key, includeDisk: false))
        XCTAssertEqual(VoicevoxDiskCacheStore.firstIrodoriPrefetchHit(gpuKey: key, usesCPU: true, canReuseGPU: true) {
            provider.prefetchedDuration(key: $0, includeDisk: true)
        }, 12.5)
        store.remove(novelID: novel)
        XCTAssertNil(provider.prefetchedDuration(key: key, includeDisk: true))
    }

    func testRepeatedProgressDoesNotScanButBlockSwitchAndLockRevisionDo() {
        var cadence = IrodoriPrefetchCadence()
        let session = VoicevoxSynthesisSession(generation: 1, playbackID: UUID())
        func scan(_ now: Double, block: Int = 2, revision: UInt64 = 4, progress: Bool = true,
                  freshSession: VoicevoxSynthesisSession? = nil) -> Bool {
            cadence.shouldScan(session: freshSession ?? session, block: block, route: (true, revision, false),
                               now: now, fromProgress: progress)
        }
        XCTAssertTrue(scan(10, progress: false))
        for hundredth in 1..<100 { XCTAssertFalse(scan(10 + Double(hundredth) / 100)) }
        XCTAssertTrue(scan(11))
        XCTAssertFalse(scan(11.05))
        XCTAssertTrue(scan(11.1, block: 3))
        XCTAssertTrue(scan(11.2, block: 3, revision: 5))
        XCTAssertTrue(scan(11.3, block: 3, revision: 5, freshSession: .init(generation: 1, playbackID: UUID())))
        XCTAssertTrue(scan(11.4, block: 3, revision: 5, progress: false))
    }

    func testForegroundAndLockShareCadenceWithoutDelayingShortBlocks() {
        var cadence = IrodoriPrefetchCadence()
        let session = VoicevoxSynthesisSession(generation: 2, playbackID: UUID())
        func scan(_ now: Double, block: Int = 0, route: (Bool, UInt64, Bool) = (false, 1, true),
                  progress: Bool = true) -> Bool {
            cadence.shouldScan(session: session, block: block, route: route, now: now, fromProgress: progress)
        }
        XCTAssertTrue(scan(10, progress: false))
        XCTAssertFalse(scan(10.1))
        XCTAssertTrue(scan(10.28, block: 1))
        XCTAssertFalse(scan(10.38, block: 1))
        XCTAssertTrue(scan(10.42, block: 1, route: (true, 2, false)))
        XCTAssertFalse(scan(10.52, block: 1, route: (true, 2, false)))
        XCTAssertFalse(scan(10.54, block: 1, route: (false, 3, false)))
        XCTAssertTrue(scan(10.60, block: 1, route: (false, 4, true)))
        XCTAssertFalse(scan(10.70, block: 1, route: (false, 4, true)))
        XCTAssertTrue(scan(11.65, block: 1, route: (false, 4, true)))
    }
}
