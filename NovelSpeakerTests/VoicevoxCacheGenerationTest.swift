//
//  VoicevoxCacheGenerationTest.swift
//  NovelSpeakerTests
//
//  音声キャッシュの生成まわりの、VOICEVOX 実体に依らない部分のテスト。
//   - 進捗の表示(「第20話『タイトル』の50%まで生成済み、合計3時間12分」)
//   - 再生位置から先に「途切れずに」貯まっている秒数の計算
//   - 再生中も生成を続けるかどうかの判断
//   - 生成の有効/無効と再開位置の記憶
//

import XCTest
import RealmSwift
@testable import NovelSpeaker

class VoicevoxCacheGenerationProgressTest: XCTestCase {

    /// 表示文言は国際化してあるので、テストの実行環境の言語に左右されないよう
    /// 日本語版の書式文字列を直接引いて期待値を組み立てる。
    /// (「第N話と言わない」等、日本語の言い回しについての決まりを確かめるため)
    private func ja(_ key: String) -> String {
        guard let path = Bundle.main.path(forResource: "ja", ofType: "lproj"),
              let bundle = Bundle(path: path) else {
            XCTFail("ja.lproj が見つかりません")
            return ""
        }
        return bundle.localizedString(forKey: key, value: nil, table: nil)
    }

    /// 実行環境の言語での表示文言。
    private func L(_ key: String) -> String {
        return NSLocalizedString(key, comment: "")
    }

    func testPercentOfChapter() {
        let progress = VoicevoxCacheGenerationProgress(
            chapterNumber: 20, chapterTitle: "邂逅", generatedBlockCount: 15, totalBlockCount: 30, totalAudioSeconds: 0)
        XCTAssertEqual(progress.chapterPercent, 50)
    }

    // ブロックが0個の話(空ページ等)で 0除算しない事。
    func testPercentWithNoBlocksDoesNotCrash() {
        let progress = VoicevoxCacheGenerationProgress(
            chapterNumber: 1, chapterTitle: "", generatedBlockCount: 0, totalBlockCount: 0, totalAudioSeconds: 0)
        XCTAssertEqual(progress.chapterPercent, 100, "作る物が無い話は作り終えている扱いにする")
    }

    // 進捗が全体を超えて見えない事(先読みが話をまたいだ時など)。
    func testPercentIsClamped() {
        let progress = VoicevoxCacheGenerationProgress(
            chapterNumber: 1, chapterTitle: "", generatedBlockCount: 40, totalBlockCount: 30, totalAudioSeconds: 0)
        XCTAssertEqual(progress.chapterPercent, 100)
    }

    // 「ここまで作れてるなら持ち出していいかな」の判断に使う表示。
    func testDescriptionShowsChapterTitleAndTotalDuration() {
        let progress = VoicevoxCacheGenerationProgress(
            chapterNumber: 20, chapterTitle: "邂逅", generatedBlockCount: 15, totalBlockCount: 30,
            totalAudioSeconds: 3 * 3600 + 12 * 60)
        let text = progress.description
        XCTAssertTrue(text.contains(String(format: L("VoicevoxCacheGeneration_PageNumberFormat"), 20)),
                      "何ページ目かが分かる事")
        XCTAssertTrue(text.contains("邂逅"), "章のタイトルが分かる事")
        XCTAssertTrue(text.contains("50%"), "そのページのどこまでかが分かる事")
        XCTAssertTrue(text.contains(VoicevoxCacheGenerationProgress.durationText(seconds: 3 * 3600 + 12 * 60)),
                      "合計で何分ぶんかが分かる事")
    }

    // 「第2話」のような言い方をしない事。
    // 実機で『第2話「第1話」の34%』という表示になり(2ページ目の章題が「第1話」だった)、
    // 何を指しているのか分からなくなった。
    func testDescriptionDoesNotSayChapterNumberAsStoryNumber() {
        let progress = VoicevoxCacheGenerationProgress(
            chapterNumber: 2, chapterTitle: "第1話", generatedBlockCount: 1, totalBlockCount: 3,
            totalAudioSeconds: 60)
        // 日本語の言い回しについての決まりなので、日本語版の書式を直接確かめる。
        XCTAssertFalse(ja("VoicevoxCacheGeneration_PageNumberFormat").contains("第"),
                       "章題と紛らわしい「第N話」表記を使わない")
        XCTAssertFalse(ja("VoicevoxCacheGeneration_PageNumberOfTotalFormat").contains("第"),
                       "章題と紛らわしい「第N話」表記を使わない")
        XCTAssertFalse(progress.description.contains("第2話"), "章題と紛らわしい「第N話」表記を使わない")
        XCTAssertTrue(progress.description.contains(String(format: L("VoicevoxCacheGeneration_PageNumberFormat"), 2)))
    }

    // 作ってある範囲が連続であるかのように読める表示をしない事。
    //
    // 100〜102ページを作った後で1ページ目に戻って生成を始めると、
    // 1ページ目付近と100〜102ページの二箇所が出来ている状態になる。
    // 「Nページ目から102ページ目まで」と読める表示はどう書いても嘘になるので、
    // 「作成済み何ページ」という、連続性を主張しない言い方にする。
    func testDescriptionDoesNotImplyContiguousCoverage() {
        let progress = VoicevoxCacheGenerationProgress(
            chapterNumber: 102, chapterTitle: "", generatedBlockCount: 1, totalBlockCount: 2,
            totalAudioSeconds: 3 * 3600, lastChapterNumber: 1000, generatedChapterCount: 87)
        let text = progress.description
        XCTAssertTrue(text.contains(String(format: L("VoicevoxCacheGeneration_PageNumberOfTotalFormat"), 102, 1000)),
                      "今どこを作っているかは出す")
        XCTAssertTrue(text.contains("87"), "作れている量はページ数で出す")
        XCTAssertTrue(L("VoicevoxCacheGeneration_StoredFormat").contains("%1$d"),
                      "作れている量はページ数で出す")
        // 連続範囲を示唆する言い方をしない(日本語の言い回しについての決まり)。
        for key in ["VoicevoxCacheGeneration_PageNumberFormat",
                    "VoicevoxCacheGeneration_PageNumberOfTotalFormat",
                    "VoicevoxCacheGeneration_GeneratingFormat",
                    "VoicevoxCacheGeneration_StoredFormat"] {
            XCTAssertFalse(ja(key).contains("から開始"), "連続範囲を示唆する言い方をしない: \(key)")
            XCTAssertFalse(ja(key).contains("まで生成済み"), "連続範囲を示唆する言い方をしない: \(key)")
        }
        XCTAssertFalse(text.contains("から開始"), "連続範囲を示唆する言い方をしない")
        XCTAssertFalse(text.contains("まで生成済み"), "連続範囲を示唆する言い方をしない")
    }

    // 止まっている時は、その理由が分かる事(「動いていないのでは」と不安にさせない)。
    func testDescriptionShowsPauseReason() {
        var progress = VoicevoxCacheGenerationProgress(
            chapterNumber: 1, chapterTitle: "", generatedBlockCount: 0, totalBlockCount: 10, totalAudioSeconds: 0)
        XCTAssertNil(progress.pauseReasonText)
        progress.isPausedByBackground = true
        XCTAssertNotNil(progress.pauseReasonText)
        XCTAssertTrue(progress.description.contains(L("VoicevoxCacheGeneration_PausedByBackground")))
        XCTAssertTrue(ja("VoicevoxCacheGeneration_PausedByBackground").contains("一時停止"))
        progress.isPausedByBackground = false
        progress.isPausedByDownload = true
        XCTAssertTrue(progress.description.contains(L("VoicevoxCacheGeneration_PausedByDownload")))
        XCTAssertTrue(ja("VoicevoxCacheGeneration_PausedByDownload").contains("更新確認"))
    }

    // 秒/分/時間の切り替わりが正しい事。文言は国際化してあるので、
    // 実行環境の言語の書式に数値を差し込んだ物と比べる。
    func testDurationTextFormats() {
        let seconds = "VoicevoxCacheGeneration_DurationSecondsFormat"
        let minutes = "VoicevoxCacheGeneration_DurationMinutesSecondsFormat"
        let hours = "VoicevoxCacheGeneration_DurationHoursMinutesFormat"
        XCTAssertEqual(VoicevoxCacheGenerationProgress.durationText(seconds: 0), String(format: L(seconds), 0))
        XCTAssertEqual(VoicevoxCacheGenerationProgress.durationText(seconds: 45), String(format: L(seconds), 45))
        XCTAssertEqual(VoicevoxCacheGenerationProgress.durationText(seconds: 62), String(format: L(minutes), 1, 2))
        XCTAssertEqual(VoicevoxCacheGenerationProgress.durationText(seconds: 3600), String(format: L(hours), 1, 0))
        XCTAssertEqual(VoicevoxCacheGenerationProgress.durationText(seconds: 3 * 3600 + 12 * 60 + 30), String(format: L(hours), 3, 12))
        // 日本語版の言い回しが変わっていない事も確かめておく。
        XCTAssertEqual(String(format: ja(seconds), 45), "45秒")
        XCTAssertEqual(String(format: ja(minutes), 1, 2), "1分2秒")
        XCTAssertEqual(String(format: ja(hours), 3, 12), "3時間12分")
    }
}

class VoicevoxCacheLeadTest: XCTestCase {

    // 「この先どれだけ持つか」は、途切れずに繋がっている分だけを数える事。
    // 穴の向こうに1時間ぶんあっても、穴に当たった時点で無音になるので意味が無い。
    func testContiguousSecondsStopsAtTheFirstGap() {
        let durations: [Double?] = [10, 20, nil, 3600]
        XCTAssertEqual(VoicevoxCacheLead.contiguousSeconds(upcomingDurations: durations), 30, accuracy: 0.01)
    }

    func testContiguousSecondsWithNoCache() {
        XCTAssertEqual(VoicevoxCacheLead.contiguousSeconds(upcomingDurations: [nil, 10]), 0, accuracy: 0.01)
        XCTAssertEqual(VoicevoxCacheLead.contiguousSeconds(upcomingDurations: []), 0, accuracy: 0.01)
    }

    func testContiguousSecondsWithEverythingCached() {
        XCTAssertEqual(VoicevoxCacheLead.contiguousSeconds(upcomingDurations: [10, 20, 30]), 60, accuracy: 0.01)
    }

    // 貯金が少なければ、再生中でも生成を続ける事。
    //
    // キャッシュから再生している間は合成の CPU がゼロなので、80% の予算が丸ごと空く。
    // 生成には最も good な条件で、ここで作っておかないと、
    // キャッシュを使い切った瞬間から無音だらけの実時間合成に戻ってしまう。
    func testKeepsGeneratingWhenTheLeadIsShort() {
        XCTAssertTrue(VoicevoxCacheLead.shouldKeepGenerating(contiguousLeadSeconds: 0))
        XCTAssertTrue(VoicevoxCacheLead.shouldKeepGenerating(contiguousLeadSeconds: 60))
    }

    // 十分に貯まっていれば作らない事(聴き終わらないかもしれない分を作るのは電池の無駄)。
    func testStopsGeneratingWhenTheLeadIsLong() {
        XCTAssertFalse(VoicevoxCacheLead.shouldKeepGenerating(contiguousLeadSeconds: 3600))
    }

    // 閾値の前後で反転する事。
    func testThresholdBoundary() {
        let threshold = VoicevoxCacheLead.keepGeneratingBelowSeconds
        XCTAssertTrue(VoicevoxCacheLead.shouldKeepGenerating(contiguousLeadSeconds: threshold - 1))
        XCTAssertFalse(VoicevoxCacheLead.shouldKeepGenerating(contiguousLeadSeconds: threshold + 1))
    }

    // 閾値は設定から変えられる事。
    // 適切な値は「どのくらい先まで聴き続けるか」「端末の速さ」で変わるので、
    // 実測だけで決め打ちにはできない。
    func testThresholdIsConfigurable() {
        let key = VoicevoxCacheLead.keepGeneratingBelowMinutesUserDefaultsKey
        let original = UserDefaults.standard.object(forKey: key)
        defer {
            if let original = original { UserDefaults.standard.set(original, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }

        UserDefaults.standard.removeObject(forKey: key)
        XCTAssertEqual(VoicevoxCacheLead.keepGeneratingBelowMinutes, VoicevoxCacheLead.defaultKeepGeneratingBelowMinutes)

        VoicevoxCacheLead.keepGeneratingBelowMinutes = 30
        XCTAssertEqual(VoicevoxCacheLead.keepGeneratingBelowSeconds, 1800, accuracy: 0.01)
        XCTAssertTrue(VoicevoxCacheLead.shouldKeepGenerating(contiguousLeadSeconds: 1200))

        // 0 にすると「再生中は生成しない」になる事。
        VoicevoxCacheLead.keepGeneratingBelowMinutes = 0
        XCTAssertFalse(VoicevoxCacheLead.shouldKeepGenerating(contiguousLeadSeconds: 0))
    }

    // 明示的に閾値を渡す形でも動く事(設定に触らずに判断を組み立てられる)。
    func testExplicitThreshold() {
        XCTAssertTrue(VoicevoxCacheLead.shouldKeepGenerating(contiguousLeadSeconds: 10, thresholdSeconds: 60))
        XCTAssertFalse(VoicevoxCacheLead.shouldKeepGenerating(contiguousLeadSeconds: 100, thresholdSeconds: 60))
    }
}

class VoicevoxCacheGenerationStateTest: XCTestCase {

    private var userDefaults: UserDefaults!
    private var suiteName: String!
    private var state: VoicevoxCacheGenerationState!

    override func setUpWithError() throws {
        try super.setUpWithError()
        suiteName = "VoicevoxCacheGenerationStateTest-\(UUID().uuidString)"
        userDefaults = UserDefaults(suiteName: suiteName)
        state = VoicevoxCacheGenerationState(userDefaults: userDefaults)
    }

    override func tearDownWithError() throws {
        UserDefaults.standard.removePersistentDomain(forName: suiteName)
        try super.tearDownWithError()
    }

    // 何もしていない小説には、勝手にディスクを使わない事。
    // 普通に聴いているだけでストレージを消費し始めるのは、断りなくやってよい事ではない。
    func testDisabledByDefault() {
        XCTAssertFalse(state.isEnabled(novelID: "novel-A"))
    }

    func testEnableAndDisable() {
        state.setEnabled(true, novelID: "novel-A")
        XCTAssertTrue(state.isEnabled(novelID: "novel-A"))
        XCTAssertFalse(state.isEnabled(novelID: "novel-B"), "他の小説には影響しない事")
        state.setEnabled(false, novelID: "novel-A")
        XCTAssertFalse(state.isEnabled(novelID: "novel-A"))
    }

    // 有効にした小説を一覧できる事(管理画面と、再生時に「ディスクへ書くか」の判定に使う)。
    func testEnabledNovelIDsCanBeListed() {
        state.setEnabled(true, novelID: "novel-A")
        state.setEnabled(true, novelID: "novel-B")
        state.setEnabled(false, novelID: "novel-B")
        XCTAssertEqual(state.enabledNovelIDs(), ["novel-A"])
    }
}


final class DownloadGenerationPauseTest: XCTestCase {
    func testIdleDoesNotPause() {
        XCTAssertFalse(DownloadQueueHolder().hasDownloadWork)
    }

    func testPreparingAndCompletingWork() {
        let holder = DownloadQueueHolder()
        let preparation = holder.beginWork()
        XCTAssertTrue(holder.hasDownloadWork)
        let request = holder.beginWork()
        holder.endWork(preparation)
        XCTAssertTrue(holder.hasDownloadWork)
        holder.endWork(request)
        XCTAssertFalse(holder.hasDownloadWork)
    }

    func testStopKeepsInFlightWorkUntilCallbackAndAllowsRestart() {
        let holder = DownloadQueueHolder()
        let old = holder.beginWork()
        holder.ClearAllQueue()
        XCTAssertTrue(holder.hasDownloadWork)
        let current = holder.beginWork()
        holder.endWork(old)
        holder.endWork(old) // duplicate old completion cannot end the new request
        XCTAssertTrue(holder.hasDownloadWork)
        holder.endWork(current)
        XCTAssertFalse(holder.hasDownloadWork)
    }

    func testRoutingWorkIsAlsoBusy() {
        let holder = DownloadQueueHolder()
        holder.nowDownloading["fixture.invalid"] = "https://fixture.invalid/1"
        XCTAssertTrue(holder.hasDownloadWork)
        holder.ClearAllQueue()
        XCTAssertFalse(holder.hasDownloadWork)
    }

    func testConcurrentLeasesCompleteWithoutLosingWork() {
        let holder = DownloadQueueHolder()
        let sentinel = holder.beginWork()
        DispatchQueue.concurrentPerform(iterations: 100) { _ in
            let token = holder.beginWork()
            XCTAssertTrue(holder.hasDownloadWork)
            holder.endWork(token)
        }
        XCTAssertTrue(holder.hasDownloadWork)
        holder.endWork(sentinel)
        XCTAssertFalse(holder.hasDownloadWork)
    }
}


extension DownloadGenerationPauseTest {
    func testQueuedWorkAndStopWithNoActiveRequest() {
        let previous = UserDefaults.standard.object(forKey: RealmUtil.UseCloudRealmKey)
        UserDefaults.standard.set(false, forKey: RealmUtil.UseCloudRealmKey)
        defer { UserDefaults.standard.set(previous, forKey: RealmUtil.UseCloudRealmKey) }
        let id = "https://pause-fixture.invalid/" + UUID().uuidString
        RealmUtil.Write { realm in
            let novel = RealmNovel(); novel.novelID = id; novel.title = "fixture"
            novel.type = .URL
            realm.add(novel)
        }
        defer { RealmUtil.Write { realm in
            if let novel = RealmNovel.SearchNovelWith(realm: realm, novelID: id) { realm.delete(novel) }
        } }
        let holder = DownloadQueueHolder()
        holder.addQueue(novelID: id)
        XCTAssertEqual(holder.GetCurrentDownloadingNovelIDArray().count, 0)
        XCTAssertEqual(holder.GetCurrentQueuedNovelIDArray(), [id])
        XCTAssertTrue(holder.hasDownloadWork)
        holder.ClearAllQueue()
        XCTAssertFalse(holder.hasDownloadWork)
    }

    func testActualPauseLoopResumesDespiteStaleBadge() async {
        let key = "NovelDownloadQueue_DownloadCount"
        let previous = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(previous, forKey: key) }
        UserDefaults.standard.set(0, forKey: key)
        let holder = DownloadQueueHolder()
        let token = holder.beginWork()
        var sleeps = 0
        var story = Story(); story.novelID = "pause-fixture-" + UUID().uuidString
        story.chapterNumber = 1; story.content = "fixture"
        await VoicevoxCacheGenerator.shared.waitWhilePaused(novelID: story.novelID, story: story,
            generatedCount: 0, totalCount: 1, downloadActivity: { holder.hasDownloadWork }, pauseSleep: {
                sleeps += 1
                UserDefaults.standard.set(9, forKey: key)
                holder.endWork(token)
            })
        XCTAssertEqual(sleeps, 1)
        XCTAssertEqual(UserDefaults.standard.integer(forKey: key), 9)
    }

    func testActualPauseLoopCancellationDoesNotWaitForDownloadCompletion() async {
        let entered = expectation(description: "paused")
        let holder = DownloadQueueHolder(); let token = holder.beginWork()
        defer { holder.endWork(token) }
        let task = Task {
            var story = Story(); story.novelID = "pause-cancel-fixture-" + UUID().uuidString
            story.chapterNumber = 1; story.content = "fixture"
            await VoicevoxCacheGenerator.shared.waitWhilePaused(novelID: story.novelID, story: story,
                generatedCount: 0, totalCount: 1, downloadActivity: { holder.hasDownloadWork }, pauseSleep: {
                    entered.fulfill()
                    try await Task.sleep(nanoseconds: 30_000_000_000)
                })
        }
        await fulfillment(of: [entered], timeout: 3)
        task.cancel()
        await task.value
        XCTAssertTrue(holder.hasDownloadWork)
    }
}

final class LockedFillPreparationMemoTest: XCTestCase {
    func testSameEpochKeepsPreparedPagesAcrossFillPassesAndNewEpochDiscardsAll() {
        var memo = VoicevoxCacheGenerator.LockedFillPreparationMemo<String>(byteLimit: 24, pageLimit: 2)
        let epoch = UUID()
        XCTAssertTrue(memo.begin(epoch: epoch))
        XCTAssertNil(memo.page(1))
        memo.store("old page one", chapter: 1, cost: 12)
        memo.store("old page two", chapter: 2, cost: 12)
        XCTAssertFalse(memo.begin(epoch: epoch))
        XCTAssertEqual(memo.page(1), "old page one")
        XCTAssertEqual(memo.page(2), "old page two")
        XCTAssertTrue(memo.begin(epoch: UUID()))
        XCTAssertNil(memo.page(1))
        XCTAssertNil(memo.page(2))
    }

    func testEvictsOlderPagesAndDoesNotRetainOversizedPages() {
        var memo = VoicevoxCacheGenerator.LockedFillPreparationMemo<String>(byteLimit: 20, pageLimit: 2)
        _ = memo.begin(epoch: UUID())
        memo.store("one", chapter: 1, cost: 10)
        memo.store("two", chapter: 2, cost: 10)
        _ = memo.page(1)
        memo.store("three", chapter: 3, cost: 10)
        XCTAssertEqual(memo.page(1), "one")
        XCTAssertNil(memo.page(2))
        XCTAssertEqual(memo.page(3), "three")
        memo.store("oversized", chapter: 4, cost: 21)
        XCTAssertNil(memo.page(4))
    }
}

final class LockedFillPreparationObservationTest: XCTestCase {
    @MainActor func testReadingProgressKeepsEpochButDictionaryEditInvalidatesIt() async throws {
        let realm = try Realm(configuration: .init(inMemoryIdentifier: UUID().uuidString))
        let novel = RealmNovel()
        novel.novelID = "locked-fill-fixture"
        let globals = RealmGlobalState()
        let rule = RealmSpeechModSetting()
        rule.before = "fixture"
        rule.after = "first"
        try realm.write {
            realm.add(novel)
            realm.add(globals)
            realm.add(rule)
        }
        let observer = VoicevoxCacheGenerator.lockedPreparationObserverForTesting()
        let session = VoicevoxSynthesisSession(generation: 1, playbackID: UUID())
        let fill = LockedIrodoriPlaybackFill(novelID: novel.novelID, chapterNumber: 1, session: session, revision: 1)
        _ = observer.lockedPreparationEpochForTesting(fill, realm: realm)
        // Let every collection deliver its initial callback before comparing epochs.
        try await Task.sleep(nanoseconds: 150_000_000)
        let first = observer.lockedPreparationEpochForTesting(fill, realm: realm)
        let nextPass = LockedIrodoriPlaybackFill(novelID: novel.novelID, chapterNumber: 2, session: session, revision: 1)
        XCTAssertEqual(observer.lockedPreparationEpochForTesting(nextPass, realm: realm), first)
        try realm.write { novel.lastReadDate = Date() }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(observer.lockedPreparationEpochForTesting(nextPass, realm: realm), first)
        try realm.write { rule.after = "changed" }
        for _ in 0..<30 {
            if observer.lockedPreparationEpochForTesting(nextPass, realm: realm) != first { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("The Realm change must invalidate retained page plans")
    }
}
