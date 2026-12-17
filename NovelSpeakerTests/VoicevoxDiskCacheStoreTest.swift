//
//  VoicevoxDiskCacheStoreTest.swift
//  NovelSpeakerTests
//
//  VOICEVOX の合成済み音声をディスクに貯めておく保存層のテスト。
//
//  背景: 背面バッテリー駆動では iOS の CPU 上限(60秒平均で1コア相当の80%)により、
//  実測で iPhone 17 Pro Max ですら 1.45倍速に届かず(必要CPU率128%)、
//  iPhone SE2 では 226% と全く歯が立たない。スケジューラ側の改善は理論下限に
//  到達済みで、事前に作って貯めておく以外に無音を無くす方法が無い。
//
//  設計の要点:
//   - 鍵は内容アドレス方式(styleId と読み上げ文字列から決まる)。読み替え辞書を
//     変更しても、変わったブロックだけが作り直しになる。
//   - 索引ファイルを持たない。壊れた索引の整合性を取る処理を書きたくないため、
//     音声の長さはファイル名自体に持たせ、容量も合計時間もディレクトリを
//     見るだけで求まるようにする。
//   - 小説ごと・話ごとのディレクトリに分ける。「20話目の何%まで作れたか」が
//     そのディレクトリを数えるだけで求まり、1ディレクトリのファイル数も数十で収まる。
//

import XCTest
import CryptoKit
@testable import NovelSpeaker

class VoicevoxDiskCacheStoreTest: XCTestCase {

    func testTemporaryDeletionPreservesPreparedAndPromotedAudioAndRejectsLateTemporaryWrites() throws {
        let old = store.writeGeneration
        try store.store(novelID: "A", chapterNumber: 1, key: "prepared", data: Data([1]), durationSeconds: 2)
        try store.store(novelID: "A", chapterNumber: 1, key: "promoted", data: Data([2]), durationSeconds: 3, area: .temporary)
        try store.store(novelID: "B", chapterNumber: 2, key: "temporary", data: Data([3]), durationSeconds: 4, area: .temporary)
        XCTAssertTrue(store.promoteToPermanent(novelID: "A", chapterNumber: 1, key: "promoted"))
        XCTAssertGreaterThan(store.removeAllTemporary(), 0)
        XCTAssertEqual(store.totalSummary().entryCount, 2)
        XCTAssertEqual(store.temporaryTotalSummary(), .empty)
        XCTAssertEqual(store.load(novelID: "A", chapterNumber: 1, key: "promoted"), Data([2]))
        XCTAssertNil(store.load(novelID: "B", chapterNumber: 2, key: "temporary"))
        try store.store(novelID: "B", chapterNumber: 2, key: "late-temp", data: Data([4]), durationSeconds: 1, area: .temporary, expectedWriteGeneration: old)
        try store.store(novelID: "B", chapterNumber: 2, key: "late-prepared", data: Data([5]), durationSeconds: 1, expectedWriteGeneration: old)
        XCTAssertEqual(store.temporaryTotalSummary(), .empty)
        XCTAssertEqual(store.totalSummary().entryCount, 3)
        XCTAssertEqual(store.removeAllTemporary(), 0)
        try store.store(novelID: "B", chapterNumber: 2, key: "new-temp", data: Data([6]), durationSeconds: 1, area: .temporary, expectedWriteGeneration: store.writeGeneration)
        XCTAssertEqual(store.temporaryTotalSummary().entryCount, 1)
    }
    func testTemporaryDeletionAndPromotionSerializeWithoutDeletingPreparedAudio() throws {
        for index in 0..<60 {
            let key = "race-" + String(index)
            try store.store(novelID: "race", chapterNumber: 1, key: key, data: Data([7]), durationSeconds: 1, area: .temporary)
            let group = DispatchGroup()
            group.enter(); DispatchQueue.global().async {
                if self.store.promoteToPermanent(novelID: "race", chapterNumber: 1, key: key) {
                    XCTAssertEqual(self.store.load(novelID: "race", chapterNumber: 1, key: key), Data([7]))
                }
                group.leave()
            }
            group.enter(); DispatchQueue.global().async { self.store.removeAllTemporary(); group.leave() }
            XCTAssertEqual(group.wait(timeout: .now() + 2), .success)
            let prepared = store.summary(novelID: "race", chapterNumber: 1).entryCount
            let reopened = VoicevoxDiskCacheStore(rootDirectory: rootDirectory)
            XCTAssertEqual(reopened.summary(novelID: "race", chapterNumber: 1).entryCount, prepared)
            XCTAssertEqual(store.temporaryTotalSummary(), .empty)
        }
        XCTAssertGreaterThanOrEqual(store.totalSummary().entryCount, 0)
    }

    private var rootDirectory: URL!
    private var store: VoicevoxDiskCacheStore!

    func testExplicitDeleteRejectsLateSynthesisWithoutAffectingOtherNovel() throws {
        let generation = store.writeGeneration
        store.remove(novelID: "deleted")
        for area in VoicevoxDiskCacheStore.Area.allCases {
            try store.store(novelID: "deleted", chapterNumber: 1, key: "late", data: Data([1]), durationSeconds: 1, area: area, expectedWriteGeneration: generation)
            try store.store(novelID: "other", chapterNumber: 1, key: "valid", data: Data([2]), durationSeconds: 1, area: area, expectedWriteGeneration: generation)
        }
        XCTAssertEqual(store.summary(novelID: "deleted").entryCount, 0)
        XCTAssertEqual(store.temporarySummary(novelID: "deleted").entryCount, 0)
        XCTAssertEqual(store.summary(novelID: "other").entryCount, 1)
        XCTAssertEqual(store.temporarySummary(novelID: "other").entryCount, 1)
        store.removeAll()
        try store.store(novelID: "other", chapterNumber: 1, key: "late-all", data: Data([3]), durationSeconds: 1, expectedWriteGeneration: generation)
        XCTAssertEqual(store.totalSummary().entryCount, 0)
        try store.store(novelID: "other", chapterNumber: 1, key: "new", data: Data([4]), durationSeconds: 1, expectedWriteGeneration: store.writeGeneration)
        XCTAssertEqual(store.totalSummary().entryCount, 1)
    }

    override func setUpWithError() throws {
        try super.setUpWithError()
        rootDirectory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("VoicevoxDiskCacheStoreTest-\(UUID().uuidString)")
        store = VoicevoxDiskCacheStore(rootDirectory: rootDirectory)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: rootDirectory)
        try super.tearDownWithError()
    }

    private func makeData(bytes: Int) -> Data {
        return Data(repeating: 0x41, count: bytes)
    }

    // MARK: - 鍵

    // 同じ内容からは常に同じ鍵が得られる事(内容アドレス方式の前提)。
    func testKeyIsStableForTheSameContent() {
        let a = VoicevoxDiskCacheStore.key(text: "こんにちは", styleId: 3)
        let b = VoicevoxDiskCacheStore.key(text: "こんにちは", styleId: 3)
        XCTAssertEqual(a, b)
    }

    // 話者が違えば別の音声なので、鍵も別である事。
    func testKeyDiffersByStyleId() {
        XCTAssertNotEqual(
            VoicevoxDiskCacheStore.key(text: "こんにちは", styleId: 3),
            VoicevoxDiskCacheStore.key(text: "こんにちは", styleId: 4)
        )
    }

    func testKeyDiffersByText() {
        XCTAssertNotEqual(
            VoicevoxDiskCacheStore.key(text: "こんにちは", styleId: 3),
            VoicevoxDiskCacheStore.key(text: "こんばんは", styleId: 3)
        )
    }

    // 鍵はそのままファイル名になるので、ファイル名に使えない文字を含まない事。
    func testKeyIsFileNameSafe() {
        let key = VoicevoxDiskCacheStore.key(text: "/../危険な\u{0}文字列\n", styleId: 0)
        XCTAssertFalse(key.isEmpty)
        XCTAssertNil(key.rangeOfCharacter(from: CharacterSet.alphanumerics.inverted),
                     "英数字だけである事(パス区切りやヌル文字が混ざるとディレクトリの外に書ける)")
    }

    // MARK: - 保存と取り出し

    func testStoreAndLoad() throws {
        let key = VoicevoxDiskCacheStore.key(text: "こんにちは", styleId: 3)
        try store.store(novelID: "novel-A", chapterNumber: 1, key: key, data: makeData(bytes: 100), durationSeconds: 1.5)
        XCTAssertEqual(store.load(novelID: "novel-A", chapterNumber: 1, key: key)?.count, 100)
    }

    func testLoadReturnsNilForUnknownKey() {
        XCTAssertNil(store.load(novelID: "novel-A", chapterNumber: 1, key: "deadbeef"))
    }

    // 保存していない小説・話を読んでも(ディレクトリが無くても)落ちない事。
    func testLoadOnMissingDirectoryIsSafe() {
        XCTAssertNil(store.load(novelID: "存在しない小説", chapterNumber: 99, key: "deadbeef"))
        XCTAssertEqual(store.summary(novelID: "存在しない小説").entryCount, 0)
        XCTAssertEqual(store.chapterNumbers(novelID: "存在しない小説"), [])
    }

    // 同じ話の同じ鍵に二度書いても重複せず、上書きになる事
    // (長さが変わるとファイル名も変わるので、消し忘れると二重に数えてしまう)。
    func testStoringTwiceOverwritesInsteadOfDuplicating() throws {
        let key = VoicevoxDiskCacheStore.key(text: "こんにちは", styleId: 3)
        try store.store(novelID: "novel-A", chapterNumber: 1, key: key, data: makeData(bytes: 100), durationSeconds: 1.5)
        try store.store(novelID: "novel-A", chapterNumber: 1, key: key, data: makeData(bytes: 200), durationSeconds: 3.0)
        XCTAssertEqual(store.load(novelID: "novel-A", chapterNumber: 1, key: key)?.count, 200)
        let summary = store.summary(novelID: "novel-A", chapterNumber: 1)
        XCTAssertEqual(summary.entryCount, 1)
        XCTAssertEqual(summary.audioSeconds, 3.0, accuracy: 0.01)
    }

    // MARK: - 集計(管理画面の「何分ぶん作れたか」)

    // 索引ファイル無しで、合計の長さと容量が求まる事。
    func testSummaryCountsDurationAndBytes() throws {
        try store.store(novelID: "novel-A", chapterNumber: 1, key: "aaaa", data: makeData(bytes: 100), durationSeconds: 12.5)
        try store.store(novelID: "novel-A", chapterNumber: 1, key: "bbbb", data: makeData(bytes: 300), durationSeconds: 7.5)
        let summary = store.summary(novelID: "novel-A", chapterNumber: 1)
        XCTAssertEqual(summary.entryCount, 2)
        XCTAssertEqual(summary.audioSeconds, 20.0, accuracy: 0.01)
        XCTAssertEqual(summary.byteCount, 400)
    }

    // 長さは秒未満まで保てる事(ブロックは数秒〜数十秒なので、丸めると合計が狂う)。
    func testDurationSurvivesSubSecondPrecision() throws {
        try store.store(novelID: "novel-A", chapterNumber: 1, key: "aaaa", data: makeData(bytes: 10), durationSeconds: 3.456)
        XCTAssertEqual(store.summary(novelID: "novel-A", chapterNumber: 1).audioSeconds, 3.456, accuracy: 0.002)
    }

    // 話ごとに分かれていて集計が混ざらない事、小説単位では合算される事。
    // (「20話目の50%まで」を出すために話ごとの数が要り、
    //   「合計3時間12分」を出すために小説単位の合算が要る)
    func testSummaryIsPerChapterAndAggregatesPerNovel() throws {
        try store.store(novelID: "novel-A", chapterNumber: 10, key: "aaaa", data: makeData(bytes: 100), durationSeconds: 10)
        try store.store(novelID: "novel-A", chapterNumber: 20, key: "bbbb", data: makeData(bytes: 100), durationSeconds: 20)
        try store.store(novelID: "novel-B", chapterNumber: 1, key: "cccc", data: makeData(bytes: 100), durationSeconds: 5)
        XCTAssertEqual(store.summary(novelID: "novel-A", chapterNumber: 10).audioSeconds, 10, accuracy: 0.01)
        XCTAssertEqual(store.summary(novelID: "novel-A", chapterNumber: 20).audioSeconds, 20, accuracy: 0.01)
        XCTAssertEqual(store.summary(novelID: "novel-A").audioSeconds, 30, accuracy: 0.01)
        XCTAssertEqual(store.totalSummary().audioSeconds, 35, accuracy: 0.01)
    }

    // どの話まで作れているかが分かる事(生成の再開位置と進捗表示に使う)。
    func testChapterNumbersAreSorted() throws {
        for chapterNumber in [20, 3, 11] {
            try store.store(novelID: "novel-A", chapterNumber: chapterNumber, key: "aaaa", data: makeData(bytes: 10), durationSeconds: 1)
        }
        XCTAssertEqual(store.chapterNumbers(novelID: "novel-A"), [3, 11, 20])
    }

    // 小説IDにファイル名として使えない文字(URLなので「/」を含む事がある)が来ても、
    // ディレクトリの外に書き出したりせずに扱える事。
    func testNovelIDWithPathCharactersIsHandled() throws {
        let novelID = "https://example.com/novel/../../etc/passwd"
        try store.store(novelID: novelID, chapterNumber: 1, key: "aaaa", data: makeData(bytes: 10), durationSeconds: 1)
        XCTAssertEqual(store.load(novelID: novelID, chapterNumber: 1, key: "aaaa")?.count, 10)
        // 保存先が root の下から出ていない事。
        let contents = try FileManager.default.contentsOfDirectory(at: rootDirectory, includingPropertiesForKeys: nil)
        XCTAssertEqual(contents.count, 1)
    }

    // MARK: - 管理画面用の一覧

    // ディレクトリ名は小説IDのハッシュで元に戻せないので、
    // 「どの小説のキャッシュか」を出せるように印を置いてある事。
    func testCachedNovelIDsCanBeListed() throws {
        try store.store(novelID: "novel-A", chapterNumber: 1, key: "aaaa", data: makeData(bytes: 10), durationSeconds: 1)
        try store.store(novelID: "novel-B", chapterNumber: 1, key: "bbbb", data: makeData(bytes: 10), durationSeconds: 1)
        XCTAssertEqual(Set(store.cachedNovelIDs()), Set(["novel-A", "novel-B"]))
    }

    func testCachedNovelIDsIsEmptyWhenNothingIsStored() {
        XCTAssertEqual(store.cachedNovelIDs(), [])
    }

    // MARK: - 削除

    func testRemoveNovelRemovesOnlyThatNovel() throws {
        try store.store(novelID: "novel-A", chapterNumber: 1, key: "aaaa", data: makeData(bytes: 100), durationSeconds: 10)
        try store.store(novelID: "novel-B", chapterNumber: 1, key: "bbbb", data: makeData(bytes: 100), durationSeconds: 20)
        store.remove(novelID: "novel-A")
        XCTAssertEqual(store.summary(novelID: "novel-A").entryCount, 0)
        XCTAssertEqual(store.summary(novelID: "novel-B").entryCount, 1)
    }

    func testRemoveChapterRemovesOnlyThatChapter() throws {
        try store.store(novelID: "novel-A", chapterNumber: 1, key: "aaaa", data: makeData(bytes: 100), durationSeconds: 10)
        try store.store(novelID: "novel-A", chapterNumber: 2, key: "bbbb", data: makeData(bytes: 100), durationSeconds: 20)
        store.remove(novelID: "novel-A", chapterNumber: 1)
        XCTAssertEqual(store.summary(novelID: "novel-A", chapterNumber: 1).entryCount, 0)
        XCTAssertEqual(store.summary(novelID: "novel-A", chapterNumber: 2).entryCount, 1)
    }

    // 「もう聴き終わった所だけ消す」ができる事。
    // 1作品が数百MBになるので、全部消すか残すかの二択だと使いづらい。
    func testRemoveChaptersBeforeGivenNumber() throws {
        for chapterNumber in [1, 5, 10, 15] {
            try store.store(novelID: "novel-A", chapterNumber: chapterNumber, key: "aaaa", data: makeData(bytes: 100), durationSeconds: 10)
        }
        XCTAssertEqual(store.summary(novelID: "novel-A", beforeChapterNumber: 10).entryCount, 2, "1話と5話が対象")
        store.removeChapters(novelID: "novel-A", beforeChapterNumber: 10)
        XCTAssertEqual(store.chapterNumbers(novelID: "novel-A"), [10, 15], "読んでいるページとその先は残す")
    }

    func testRemoveAllRemovesEverything() throws {
        try store.store(novelID: "novel-A", chapterNumber: 1, key: "aaaa", data: makeData(bytes: 100), durationSeconds: 10)
        try store.store(novelID: "novel-B", chapterNumber: 1, key: "bbbb", data: makeData(bytes: 100), durationSeconds: 20)
        store.removeAll()
        XCTAssertEqual(store.totalSummary().entryCount, 0)
    }

    // 読み替え辞書の変更などで内容が変わった時、要らなくなった物だけを消せる事
    // (作り直しに数十分かかるので、全消しにはできない)。
    func testRemovingEntriesNotInTheKeepListLeavesTheRest() throws {
        for key in ["keep1", "keep2", "stale"] {
            try store.store(novelID: "novel-A", chapterNumber: 1, key: key, data: makeData(bytes: 10), durationSeconds: 1)
        }
        store.removeEntries(novelID: "novel-A", chapterNumber: 1, notIn: ["keep1", "keep2"])
        XCTAssertNotNil(store.load(novelID: "novel-A", chapterNumber: 1, key: "keep1"))
        XCTAssertNotNil(store.load(novelID: "novel-A", chapterNumber: 1, key: "keep2"))
        XCTAssertNil(store.load(novelID: "novel-A", chapterNumber: 1, key: "stale"))
    }

    // 消す前に「どれだけ無駄になっているか」を数えられる事。
    // 消してから量が分かっても遅いので、先に見せるために使う。
    func testSummaryOfEntriesNotInTheKeepList() throws {
        for key in ["keep1", "keep2", "stale1", "stale2"] {
            try store.store(novelID: "novel-A", chapterNumber: 1, key: key, data: makeData(bytes: 100), durationSeconds: 10)
        }
        let unused = store.summary(novelID: "novel-A", chapterNumber: 1, notIn: ["keep1", "keep2"])
        XCTAssertEqual(unused.entryCount, 2)
        XCTAssertEqual(unused.audioSeconds, 20, accuracy: 0.01)
        XCTAssertEqual(unused.byteCount, 200)
        // 数えただけで消えていない事。
        XCTAssertEqual(store.summary(novelID: "novel-A", chapterNumber: 1).entryCount, 4)
    }

    // MARK: - 存在確認と長さ

    // 生成の再開時に「どこまで作れているか」を数えるため、
    // 中身を読まずに有無だけを高速に判定できる事。
    func testContainsDoesNotRequireReadingTheData() throws {
        try store.store(novelID: "novel-A", chapterNumber: 1, key: "aaaa", data: makeData(bytes: 10), durationSeconds: 1)
        XCTAssertTrue(store.contains(novelID: "novel-A", chapterNumber: 1, key: "aaaa"))
        XCTAssertFalse(store.contains(novelID: "novel-A", chapterNumber: 1, key: "bbbb"))
        XCTAssertFalse(store.contains(novelID: "novel-A", chapterNumber: 2, key: "aaaa"))
    }

    // 「この先どれだけ再生ぶんが貯まっているか」を、音声を読まずに測れる事。
    // 再生中に生成を続けるかどうかの判断に使う。
    func testDurationIsAvailableWithoutReadingTheData() throws {
        try store.store(novelID: "novel-A", chapterNumber: 1, key: "aaaa", data: makeData(bytes: 10), durationSeconds: 12.75)
        XCTAssertEqual(store.durationSeconds(novelID: "novel-A", chapterNumber: 1, key: "aaaa") ?? 0, 12.75, accuracy: 0.002)
        XCTAssertNil(store.durationSeconds(novelID: "novel-A", chapterNumber: 1, key: "bbbb"))
    }

    // MARK: - バックアップ除外

    // iCloud/iTunes バックアップに含めない事。
    // 合成し直せる物であり、1作品で数百MBになるため、含めると利用者の
    // バックアップ容量を無断で食い潰す事になる。
    func testCacheDirectoryIsExcludedFromBackup() throws {
        try store.store(novelID: "novel-A", chapterNumber: 1, key: "aaaa", data: makeData(bytes: 10), durationSeconds: 1)
        let values = try rootDirectory.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)
    }

    // MARK: - 並行アクセス

    // 生成中(書き込み)に再生(読み出し)が走っても壊れない事。
    func testConcurrentStoreAndLoadIsSafe() {
        DispatchQueue.concurrentPerform(iterations: 100) { i in
            try? self.store.store(novelID: "novel-A", chapterNumber: 1, key: "key\(i)", data: self.makeData(bytes: 50), durationSeconds: 1)
            _ = self.store.load(novelID: "novel-A", chapterNumber: 1, key: "key\(i / 2)")
        }
        XCTAssertEqual(store.summary(novelID: "novel-A", chapterNumber: 1).entryCount, 100)
    }
}

final class VoicevoxDiskCacheHexCompatibilityTest: XCTestCase {
    func testLegacyHexRemainsExactlyTheSameForCPUAndGPUKeys() {
        func oldHex(_ input: String) -> String {
            SHA256.hash(data: Data(input.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        for n in 0..<256 {
            let text = "\(n)::日本語。  <注記> 🐈\n\(n)"
            let signature = "test-signature-\(n % 7)"
            let gpu = oldHex(IrodoriNovelSpeechText.cachePayload(text: text, modelSignature: signature))
            let cpu = oldHex("irodori-cpu-pdd-apple-v1::" + gpu)
            XCTAssertEqual(VoicevoxDiskCacheStore.key(text: text, preparedIrodoriSignature: signature), gpu)
            XCTAssertEqual(VoicevoxDiskCacheStore.key(text: text, preparedIrodoriSignature: signature, irodoriCPU: true), cpu)
        }
    }
}
