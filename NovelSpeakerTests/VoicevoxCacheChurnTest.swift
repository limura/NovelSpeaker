//
//  VoicevoxCacheChurnTest.swift
//  NovelSpeakerTests
//
//  「裏の作り足し」と「一時分の刈り取り」が噛み合って、
//  再生の目の前の音声を延々と作り直し続ける状態を再現するテスト。
//
//  実機ログ(2026-08-22, 3時間半の連続再生)で観測したもの:
//   - 同じ本文の作り直しが、生成の6〜9割に達する時間帯が周期的に現れる
//   - その間ずっと「貯めてあった分」が 0本、貯金は45秒前後で張り付き
//   - 10〜16秒の長い無音が、その時間帯にだけ集中する
//
//  原因は2つで、片方だけでは起きない:
//   A. 貯金の集計が次話以降を `permanent` でしか見ておらず、
//      裏の作り足しが置く `temporary` が数えられない。
//      → 「15分貯まったら止める」に永遠に到達せず、小説の最後まで作り続ける。
//   B. 刈り取りが更新時刻の古い順に消すため、A で何十話も先まで作られると
//      聴き終わった分を消し尽くした後、**一番古い = 再生ヘッドのすぐ前**を消し始める。
//      → 消される → 再生側が作り直す → 書き込みがまた刈り取りを呼ぶ、の自己増殖。
//
//  どちらも3時間動かさないと出ない類なので、ここで固定しておく。
//

import XCTest
@testable import NovelSpeaker

class VoicevoxCacheChurnTest: XCTestCase {

    private var root: URL!
    private var store: VoicevoxDiskCacheStore!

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("vvchurn-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = VoicevoxDiskCacheStore(rootDirectory: root)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private let novelID = "churn-novel"

    /// 1話ぶんの一時分を置く。作った時刻は「作り足しが前から順に書いた」順にする。
    @discardableResult
    private func putChapter(_ chapterNumber: Int, seconds: Double, writtenAt: Date? = nil) throws -> String {
        let text = "churn-\(chapterNumber)話"
        let key = VoicevoxDiskCacheStore.key(text: text, styleId: 3)
        try store.store(novelID: novelID, chapterNumber: chapterNumber, key: key,
                        data: Data(repeating: 0xAB, count: 1024),
                        durationSeconds: seconds, area: .temporary)
        if let writtenAt = writtenAt {
            let fileName = "\(key)_\(Int((seconds * 1000).rounded())).m4a"
            let url = try XCTUnwrap(findFile(named: fileName), "置いたはずの \(fileName) が見つからない")
            try FileManager.default.setAttributes([.modificationDate: writtenAt], ofItemAtPath: url.path)
        }
        return key
    }

    private func hasChapter(_ chapterNumber: Int) -> Bool {
        let key = VoicevoxDiskCacheStore.key(text: "churn-\(chapterNumber)話", styleId: 3)
        return store.contains(novelID: novelID, chapterNumber: chapterNumber, key: key)
    }

    private func findFile(named fileName: String) -> URL? {
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else {
            return nil
        }
        for case let url as URL in enumerator where url.lastPathComponent == fileName {
            return url
        }
        return nil
    }

    // MARK: - A: 貯金の集計

    // ★裏の作り足しが置いた分(一時分)も貯金として数える事。
    //
    // 数えられないと「まだ15分に足りない」と判定し続け、
    // 作り足しが小説の最後まで止まらなくなる(これが B の前提条件になる)。
    func testLeadCountsTemporaryAudioOfFollowingChapters() throws {
        try putChapter(2, seconds: 300)
        try putChapter(3, seconds: 300)

        // 今の話は最後まで揃っている(穴が無い)ので、次話以降も数えにいく。
        let lead = VoicevoxCacheLead.contiguousLeadSeconds(
            store: store, novelID: novelID, chapterNumber: 1,
            upcomingDurations: [10, 10])

        XCTAssertEqual(lead, 620, accuracy: 0.01,
                       "次話以降の一時分が貯金に数えられていない(=作り足しが止まらなくなる)")
    }

    // 作らせた分だけを数えていた頃の挙動が、そのまま残っている事の確認。
    func testLeadStillCountsPermanentAudioOfFollowingChapters() throws {
        let key = VoicevoxDiskCacheStore.key(text: "churn-2話-permanent", styleId: 3)
        try store.store(novelID: novelID, chapterNumber: 2, key: key,
                        data: Data(repeating: 0xAB, count: 1024),
                        durationSeconds: 300, area: .permanent)

        let lead = VoicevoxCacheLead.contiguousLeadSeconds(
            store: store, novelID: novelID, chapterNumber: 1,
            upcomingDurations: [10])
        XCTAssertEqual(lead, 310, accuracy: 0.01)
    }

    // 今の話に穴がある間は、次話以降を数えない(穴に当たった時点で無音になるため)。
    func testLeadStopsAtAGapInTheCurrentChapter() throws {
        try putChapter(2, seconds: 300)

        let lead = VoicevoxCacheLead.contiguousLeadSeconds(
            store: store, novelID: novelID, chapterNumber: 1,
            upcomingDurations: [10, nil, 10])
        XCTAssertEqual(lead, 10, accuracy: 0.01)
    }

    // Fixture for the lock-to-unlock incident. Simulate two chapters using test
    // cache entries, without models, timing, or touching the real audio cache.
    func testCPUOnlyNextChapterCountsAsLeadButIsNotAGPUCacheHitAfterHandoff() throws {
        let gpuKey = VoicevoxDiskCacheStore.key(text: "次の話の最初のセリフ",
            preparedIrodoriSignature: "fixture-voice")
        let cpuKey = VoicevoxDiskCacheStore.cpuKey(fromGPUKey: gpuKey)
        try store.store(novelID: novelID, chapterNumber: 2, key: cpuKey,
            data: Data(repeating: 0xAB, count: 1024), durationSeconds: 115, area: .temporary)

        let lead = VoicevoxCacheLead.contiguousLeadSeconds(store: store, novelID: novelID,
            chapterNumber: 1, upcomingDurations: [2])
        XCTAssertEqual(lead, 117, accuracy: 0.01)
        XCTAssertTrue(VoicevoxCacheLead.shouldKeepGenerating(contiguousLeadSeconds: lead, thresholdSeconds: 900 * VoicevoxCacheLead.resumeGeneratingRatio))
        XCTAssertTrue(store.contains(novelID: novelID, chapterNumber: 2, key: cpuKey))
        XCTAssertFalse(store.contains(novelID: novelID, chapterNumber: 2, key: gpuKey))

        let session = VoicevoxSynthesisSession(generation: 1, playbackID: UUID())
        let handoff = IrodoriForegroundAudioHandoff()
        handoff.noteBackgroundAudio(session: session, revision: 1)
        XCTAssertTrue(handoff.allowsReuse(session: session, revision: 2), "解除直後にGPU版がなければCPU版を採用できる")
        XCTAssertTrue(handoff.allowsReuse(session: session, revision: 2), "次の話も同じ連続再生ならCPU版を採用できる")
    }

    // MARK: - 起動と停止の往復

    // ★止める線と始める線をずらしてある事。
    //
    // 同じ線だと、閾値ちょうどで止まった直後に再生が少し進んで下回り、
    // また始まって少し作っては止まる、を繰り返す
    // (実機で30秒ごとに20分間で30往復した)。
    func testGeneratorDoesNotRestartRightAfterReachingTheThreshold() {
        let threshold = VoicevoxCacheLead.keepGeneratingBelowSeconds
        // 閾値をちょっと下回っただけ = まだ始めない。
        XCTAssertFalse(VoicevoxCacheLead.shouldResumeGenerating(contiguousLeadSeconds: threshold - 10),
                       "止めた直後にまた始まってしまう")
        // 十分に減ったら始める。
        XCTAssertTrue(VoicevoxCacheLead.shouldResumeGenerating(contiguousLeadSeconds: threshold * 0.5))
        // 走っている間は下限まで作り続ける(こちらは従来どおり)。
        XCTAssertTrue(VoicevoxCacheLead.shouldKeepGenerating(contiguousLeadSeconds: threshold - 10))
        XCTAssertFalse(VoicevoxCacheLead.shouldKeepGenerating(contiguousLeadSeconds: threshold + 10))
    }

    // MARK: - B: 刈り取りが再生の目の前を消さない事

    // ★これから再生する所を刈り取らない事。
    //
    // 作り足しは前から順に書くので、**再生ヘッドの直前が一番古い**。
    // 更新時刻だけで消すと、聴き終わった分を消し尽くした後に
    // 「次に鳴らす1本」を消し始め、作り直し→書き込み→また刈り取り、と回り続ける。
    func testTrimDoesNotRemoveAudioAtOrAheadOfPlayback() throws {
        let base = Date(timeIntervalSince1970: 1_000_000)
        // 作り足しは1話から順に書いていったので、話番号の順に古い。
        for chapterNumber in 1...5 {
            try putChapter(chapterNumber, seconds: 300,
                           writtenAt: base.addingTimeInterval(Double(chapterNumber) * 60))
        }

        // 今読んでいるのは3話。消せるのは 1・2・4・5話の合計20分。
        // 10分に収めるので、聴き終わった分(1話・2話)を遠い方から捨てれば足りる。
        store.trimTemporary(novelID: novelID, keepingSeconds: 600, playbackChapterNumber: 3)

        XCTAssertFalse(hasChapter(1), "一番後ろの聴き終わった分が残っている")
        XCTAssertFalse(hasChapter(2), "聴き終わった分が残っている")
        XCTAssertTrue(hasChapter(3), "今まさに読んでいる話が刈り取られている")
        XCTAssertTrue(hasChapter(4), "次に読む話が刈り取られている")
        XCTAssertTrue(hasChapter(5), "この先の分は、聴き終わった分だけで足りるうちは消さない")
    }

    // ★聴き終わった分だけでは収まらない時は、この先の分を**遠い方から**捨てる。
    // 近い方(次に読む話)から捨てると、再生が追いついた時に作り直しになる。
    func testTrimRemovesTheFarthestAheadWhenListenedChaptersAreNotEnough() throws {
        let base = Date(timeIntervalSince1970: 1_000_000)
        // 聴き終わった分は無く、今の3話とこの先の4〜6話だけ。
        for chapterNumber in 3...6 {
            try putChapter(chapterNumber, seconds: 300,
                           writtenAt: base.addingTimeInterval(Double(chapterNumber) * 60))
        }

        // 消せるのは 4・5・6話の15分。5分に収める = 遠い方から2話ぶん消える。
        store.trimTemporary(novelID: novelID, keepingSeconds: 300, playbackChapterNumber: 3)

        XCTAssertTrue(hasChapter(3), "今読んでいる話が刈り取られている")
        XCTAssertTrue(hasChapter(4), "次に読む話が刈り取られている(作り直しになる)")
        XCTAssertFalse(hasChapter(5))
        XCTAssertFalse(hasChapter(6), "一番先の分が残っている")
    }

    // 収まっているなら何も消さない事。
    func testTrimKeepsEverythingWhenTheDeletablePartFitsInTheBudget() throws {
        let base = Date(timeIntervalSince1970: 1_000_000)
        for chapterNumber in 1...5 {
            try putChapter(chapterNumber, seconds: 300,
                           writtenAt: base.addingTimeInterval(Double(chapterNumber) * 60))
        }

        // 消せるのは今読んでいる3話を除いた20分。予算20分なので何も消さない。
        store.trimTemporary(novelID: novelID, keepingSeconds: 1200, playbackChapterNumber: 3)

        for chapterNumber in 1...5 {
            XCTAssertTrue(hasChapter(chapterNumber), "\(chapterNumber)話が消えている")
        }
    }

    // ★予算は「消せる物」だけで見る事。
    //
    // 今読んでいる話は消さないと決めてあるのに、予算の計算には入れていた。
    // 実機では1話が約15分あり、予算(後ろ10分+先15分=25分)の大半を
    // 消せない話が埋めてしまうので、作り足したばかりの**この先の分**が消され、
    // 再生が追いつくとまた作り直す、という緩い堂々巡りになっていた。
    func testBudgetIgnoresTheChapterBeingPlayed() throws {
        let base = Date(timeIntervalSince1970: 1_000_000)
        // 今読んでいる3話が15分。前後は合わせて10分しかない。
        try putChapter(2, seconds: 300, writtenAt: base)
        try putChapter(3, seconds: 900, writtenAt: base.addingTimeInterval(60))
        try putChapter(4, seconds: 300, writtenAt: base.addingTimeInterval(120))

        // 予算25分。消せる物は前後の10分だけなので、何も消す必要が無い。
        store.trimTemporary(novelID: novelID, keepingSeconds: 1500, playbackChapterNumber: 3)

        XCTAssertTrue(hasChapter(2), "聴き終わった分が消えている")
        XCTAssertTrue(hasChapter(3))
        XCTAssertTrue(hasChapter(4), "この先の分が消えている(作り直しになる)")
    }

    // 今の話だけで予算を超えていても、今の話は消さない
    // (消せば次に鳴らす1本が無くなり、作り直しの堂々巡りに戻るため)。
    func testTrimKeepsTheChapterBeingPlayedEvenWhenItAloneExceedsTheBudget() throws {
        let base = Date(timeIntervalSince1970: 1_000_000)
        try putChapter(1, seconds: 300, writtenAt: base)
        try putChapter(2, seconds: 1800, writtenAt: base.addingTimeInterval(60))

        store.trimTemporary(novelID: novelID, keepingSeconds: 600, playbackChapterNumber: 2)

        XCTAssertTrue(hasChapter(2), "今読んでいる話が丸ごと消えている")
        // 消せるのは1話の5分だけなので、予算(10分)に収まっていて消す必要が無い。
        // 今読んでいる話が長い事に引きずられて、他が巻き添えで消えてはいけない。
        XCTAssertTrue(hasChapter(1), "消せない話の長さに引きずられて、他が消えている")
    }

    // 再生位置が分からない時は、これまでどおり古い順に消す。
    func testTrimFallsBackToOldestFirstWhenPlaybackPositionIsUnknown() throws {
        let base = Date(timeIntervalSince1970: 1_000_000)
        for chapterNumber in 1...3 {
            try putChapter(chapterNumber, seconds: 300,
                           writtenAt: base.addingTimeInterval(Double(chapterNumber) * 60))
        }

        store.trimTemporary(novelID: novelID, keepingSeconds: 600, playbackChapterNumber: nil)

        XCTAssertFalse(hasChapter(1))
        XCTAssertTrue(hasChapter(2))
        XCTAssertTrue(hasChapter(3))
    }
}

extension VoicevoxCacheChurnTest {
    func testDisplayedTemporaryMinutesIncludeProtectedCurrentChapterBeyondBudget() throws {
        for protectedSeconds: Double in [720, 360] {
            let isolated = VoicevoxDiskCacheStore(rootDirectory: root.appendingPathComponent(UUID().uuidString))
            try isolated.store(novelID: "fixture", chapterNumber: 1, key: "behind", data: Data([1]), durationSeconds: 1500, area: .temporary)
            try isolated.store(novelID: "fixture", chapterNumber: 2, key: "current", data: Data([2]), durationSeconds: protectedSeconds, area: .temporary)
            _ = isolated.trimTemporary(novelID: "fixture", keepingSeconds: 1500, playbackChapterNumber: 2)
            XCTAssertEqual(isolated.temporaryTotalSummary().audioSeconds / 60, 25 + protectedSeconds / 60)
        }
    }
}

private final class TrimCountingFileManager: FileManager, @unchecked Sendable {
    var reads: [String] = []
    var attributeReads: [String] = []
    override func contentsOfDirectory(atPath path: String) throws -> [String] {
        reads.append(path)
        return try super.contentsOfDirectory(atPath: path)
    }
    override func attributesOfItem(atPath path: String) throws -> [FileAttributeKey: Any] {
        attributeReads.append(path)
        return try super.attributesOfItem(atPath: path)
    }
    func reset() { reads.removeAll(); attributeReads.removeAll() }
}

extension VoicevoxCacheChurnTest {
    func testTrimUnderBudgetDoesNotStatFilesOrRescanIndexedChaptersOnEverySave() throws {
        let files = TrimCountingFileManager()
        let cache = VoicevoxDiskCacheStore(rootDirectory: root.appendingPathComponent("trim-probe"), fileManager: files)
        let id = "trim-probe"
        try cache.store(novelID: id, chapterNumber: 1, key: "earlier", data: Data([1]), durationSeconds: 59, area: .temporary)
        try cache.store(novelID: id, chapterNumber: 2, key: "current-a", data: Data([2]), durationSeconds: 900, area: .temporary)
        files.reset()
        XCTAssertEqual(cache.trimTemporary(novelID: id, keepingSeconds: 60, playbackChapterNumber: 2), 0)
        XCTAssertTrue(files.attributeReads.isEmpty, "Only durations are needed while under budget")
        XCTAssertFalse(files.reads.contains { $0.hasSuffix("/2") }, "Don't enumerate the protected chapter")

        try cache.store(novelID: id, chapterNumber: 2, key: "current-b", data: Data([3]), durationSeconds: 10, area: .temporary)
        files.reset()
        XCTAssertEqual(cache.trimTemporary(novelID: id, keepingSeconds: 60, playbackChapterNumber: 2), 0)
        XCTAssertTrue(files.attributeReads.isEmpty)
        XCTAssertFalse(files.reads.contains { $0.hasSuffix("/1") || $0.hasSuffix("/2") }, "An unchanged earlier chapter needs no rescan")
    }

    func testTrimDurationIndexTracksReplacementPromotionAndDeletion() throws {
        let files = TrimCountingFileManager()
        let cache = VoicevoxDiskCacheStore(rootDirectory: root.appendingPathComponent("trim-mutations"), fileManager: files)
        let id = "trim-mutations"
        func put(_ chapter: Int, _ key: String, _ seconds: Double) throws {
            try cache.store(novelID: id, chapterNumber: chapter, key: key, data: Data([1, 2]), durationSeconds: seconds, area: .temporary)
        }
        try put(1, "a", 15); try put(3, "b", 15)
        XCTAssertEqual(cache.trimTemporary(novelID: id, keepingSeconds: 60, playbackChapterNumber: 2), 0)
        try put(1, "a", 50)
        XCTAssertEqual(cache.trimTemporary(novelID: id, keepingSeconds: 60, playbackChapterNumber: 2), 2)
        XCTAssertFalse(cache.contains(novelID: id, chapterNumber: 1, key: "a"))
        XCTAssertTrue(cache.promoteToPermanent(novelID: id, chapterNumber: 3, key: "b"))
        try put(1, "c", 56)
        files.reset()
        XCTAssertEqual(cache.trimTemporary(novelID: id, keepingSeconds: 60, playbackChapterNumber: 2), 0)
        XCTAssertTrue(files.attributeReads.isEmpty, "The promoted entry no longer counts as temporary")
        cache.remove(novelID: id)
        try put(1, "d", 45)
        XCTAssertEqual(cache.trimTemporary(novelID: id, keepingSeconds: 60, playbackChapterNumber: 2), 0)
        XCTAssertTrue(cache.contains(novelID: id, chapterNumber: 1, key: "d"))
    }
}
