//
//  NovelDownloaderMissingChapterTests.swift
//  novelspeaker
//
//  Created by 飯村卓司 on 2026/01/14.
//  Copyright © 2026 IIMURA Takuji. All rights reserved.
//


import XCTest
import RealmSwift
import CloudKit
import IceCream
@testable import NovelSpeaker

final class NovelDownloaderMissingChapterTests: XCTestCase {
    /// 用意していただく「1〜17 まで連番で本文を返す URL」
    private let testNovelURLString = "https://limura.github.io/NovelSpeaker/topics/jp/00001.html"
    private var testNovelID: String { return testNovelURLString }
    private let testChapterRange = 1...17

    private func chapterUrl(_ chapterNumber: Int) -> String {
        return "https://limura.github.io/NovelSpeaker/topics/jp/\(String(format: "%05d", chapterNumber)).html"
    }

    override func setUpWithError() throws {
        try super.setUpWithError()

        // ローカル Realm を使う前提（iCloud は使わない）
        UserDefaults.standard.set(false, forKey: RealmUtil.UseCloudRealmKey)

        // 該当小説のデータを全消し
        RealmUtil.Write { realm in
            if let novel = RealmNovel.SearchNovelWith(realm: realm, novelID: testNovelID) {
                realm.delete(novel)
            }
            RealmStoryBulk.RemoveAllStoryWith(realm: realm, novelID: testNovelID)
        }

        // Novel エントリだけは毎回作っておく
        RealmUtil.Write { realm in
            let novel = RealmNovel()
            novel.novelID = testNovelID
            novel.url = testNovelURLString
            novel.title = "Test Novel 1-17"
            realm.add(novel, update: .modified)
        }

        // ダウンロードを止めないようにする
        NovelDownloadQueue.shared.isDownloadStop = false
        // 書き込みバッファもクリアしておく
        NovelDownloader.FlushAllWritePool()

        // この fixture(limura.github.io/NovelSpeaker/topics)は SiteInfo に専用エントリがあり、
        // それが無いと本文(pageElement)も nextLink も抽出できず、ダウンロードが空振りする。
        // SiteInfo のロードは非同期なので、待たずに走らせるとクリーン環境(キャッシュ無し)では必ず空になる。
        // 実SiteInfoのロード完了を待ってからテストする(配布される topics 文書の SiteInfo が今も機能していることの確認も兼ねる)。
        let siteInfoReadyExp = expectation(description: "SiteInfo ready")
        StoryHtmlDecoder.shared.WaitLoadSiteInfoReady { _ in
            siteInfoReadyExp.fulfill()
        }
        wait(for: [siteInfoReadyExp], timeout: 30.0)
    }

    override func tearDownWithError() throws {
        NiftyUtility.httpRequestObserver = nil
        NovelDownloadQueue.shared.isDownloadStop = true
        NovelDownloader.FlushAllWritePool()
        try super.tearDownWithError()
    }

    // 1. まっさらな状態から 1〜17 を取り込めること
    func testDownloadFromEmptyCreates1to17() throws {
        let exp = expectation(description: "download completes")

        let fetcher = StoryFetcher()
        NovelDownloader.startDownload(
            novelID: testNovelID,
            fetcher: fetcher,
            currentState: nil,
            chapterNumber: 0,
            downloadCount: 0,
            successAction: { novelID, _ in
                XCTAssertEqual(novelID, self.testNovelID)
                exp.fulfill()
            },
            failedAction: { _, _, errorDescription in
                //XCTFail("download failed: \(errorDescription)")
                exp.fulfill()
            }
        )

        wait(for: [exp], timeout: 60.0)

        // 1〜17 が揃っているかチェック
        RealmUtil.RealmBlock { realm in
            let matrix = RealmStoryBulk.GetAllChapterNumberFor(realm: realm, novelID: self.testNovelID)
            let all = Array(matrix.joined())
            XCTAssertEqual(all.sorted(), Array(self.testChapterRange))
        }
    }

    // 2. 途中が歯抜け(1,2,3,6,7)の状態から再ダウンロードすると 1〜17 が揃い、
    //    既存の章の内容は上書きされないこと
    func testDownloadFromMissingMiddleFills4and5WithoutOverwriting() throws {
        // 事前に 1,2,3,6,7 だけ入れておく（ユーザが編集済みの内容を想定）
        RealmUtil.Write { realm in
            var stories: [NovelSpeaker.Story] = []
            for ch in [1, 2, 3, 6, 7] {
                var s = Story()
                s.novelID = self.testNovelID
                s.chapterNumber = ch
                s.content = "edited \(ch)"
                s.subtitle = "ch \(ch)"
                s.url = self.chapterUrl(ch)
                s.downloadDate = Date()
                stories.append(s)
            }
            _ = RealmStoryBulk.SetStoryArrayWith_new2(realm: realm, novelID: self.testNovelID, storyArray: stories)
        }

        var accessedUrls:[String] = []
        NiftyUtility.httpRequestObserver = { url in
            let urlString = url.absoluteString
            if urlString.hasPrefix("https://limura.github.io/NovelSpeaker/topics/jp/"),
               urlString.hasSuffix(".html") {
                accessedUrls.append(urlString)
            }
        }

        let exp = expectation(description: "download completes")

        RealmUtil.RealmBlock { realm in
            print("NDMCT: before:", RealmStoryBulk.GetAllChapterNumberFor(realm: realm, novelID: self.testNovelID))
        }
        
        let fetcher = StoryFetcher()
        NovelDownloader.startDownload(
            novelID: testNovelID,
            fetcher: fetcher,
            currentState: nil,
            chapterNumber: 0,
            downloadCount: 0,
            successAction: { novelID, _ in
                XCTAssertEqual(novelID, self.testNovelID)
                exp.fulfill()
            },
            failedAction: { _, _, errorDescription in
                //XCTFail("download failed: \(errorDescription)")
                exp.fulfill()
            }
        )

        wait(for: [exp], timeout: 60.0)

        RealmUtil.RealmBlock { realm in
            print("NDMCT: after:", RealmStoryBulk.GetAllChapterNumberFor(realm: realm, novelID: self.testNovelID))
        }

        RealmUtil.RealmBlock { realm in
            let matrix = RealmStoryBulk.GetAllChapterNumberFor(realm: realm, novelID: self.testNovelID)
            let all = Array(matrix.joined())
            XCTAssertEqual(all.sorted(), Array(self.testChapterRange))
        }

        // 既存章(1,2,3,6,7)が上書きされていないこと
        RealmUtil.RealmBlock { realm in
            for ch in [1, 2, 3, 6, 7] {
                let story = RealmStoryBulk.SearchStoryWith(realm: realm, novelID: self.testNovelID, chapterNumber: ch)
                XCTAssertEqual(story?.content, "edited \(ch)")
            }
        }

        // アクセスされたURLが期待範囲内であることを確認
        let expectedChapterSet = Set(([3, 4, 5] + Array(7...17)).map { self.chapterUrl($0) })
        let accessedSet = Set(accessedUrls)
        // 公開ガイドの17話に次へのリンクがある時だけ、18話への探索リクエストが発生する。
        let unexpected = accessedSet.subtracting(expectedChapterSet.union([chapterUrl(18)])).sorted()
        let missing = expectedChapterSet.subtracting(accessedSet).sorted()
        XCTAssertTrue(unexpected.isEmpty, "unexpected accesses: \(unexpected)")
        XCTAssertTrue(missing.isEmpty, "missing accesses: \(missing)")
    }

    // 3. すでに 1〜17 が揃っている状態で再ダウンロードしても 1〜17 のまま変わらないこと
    func testDownloadWhenAlreadyCompleteDoesNotDuplicate() throws {
        // 事前に 1〜17 を全部入れておく
        RealmUtil.Write { realm in
            var stories: [NovelSpeaker.Story] = []
            for ch in self.testChapterRange {
                var s = Story()
                s.novelID = self.testNovelID
                s.chapterNumber = ch
                s.content = "dummy \(ch)"
                s.subtitle = "ch \(ch)"
                s.url = self.chapterUrl(ch)
                s.downloadDate = Date()
                stories.append(s)
            }
            _ = RealmStoryBulk.SetStoryArrayWith_new2(realm: realm, novelID: self.testNovelID, storyArray: stories)
        }

        let exp = expectation(description: "download completes")

        let fetcher = StoryFetcher()
        NovelDownloader.startDownload(
            novelID: testNovelID,
            fetcher: fetcher,
            currentState: nil,
            chapterNumber: 0,
            downloadCount: 0,
            successAction: { novelID, _ in
                XCTAssertEqual(novelID, self.testNovelID)
                exp.fulfill()
            },
            failedAction: { _, _, errorDescription in
                //XCTFail("download failed: \(errorDescription)")
                exp.fulfill()
            }
        )

        wait(for: [exp], timeout: 60.0)

        RealmUtil.RealmBlock { realm in
            let matrix = RealmStoryBulk.GetAllChapterNumberFor(realm: realm, novelID: self.testNovelID)
            let all = Array(matrix.joined())
            // 件数と内容が 1〜17 のままか
            XCTAssertEqual(all.count, self.testChapterRange.count)
            XCTAssertEqual(all.sorted(), Array(self.testChapterRange))
        }
    }
}

/// 取得済み本文を使う保存ガード。WebやCloudKitに接続しない。
final class NovelDownloadAppendGuardTests: XCTestCase {
    private func story(_ chapter: Int, _ id: String, content: String? = nil) -> NovelSpeaker.Story {
        var result = NovelSpeaker.Story()
        result.novelID = id
        result.chapterNumber = chapter
        result.content = content ?? "fixture \(chapter)"
        result.url = "\(id)/\(chapter)"
        return result
    }

    private func withFixture(_ body: (Realm, RealmNovel, String) throws -> Void) throws {
        let unique = UUID().uuidString
        let config = Realm.Configuration(inMemoryIdentifier: unique)
        let id = "https://example.invalid/\(unique)"
        try RealmUtil.withTemporaryRealmForTesting(configuration: config) {
            let realm = try Realm(configuration: config)
            let novel = RealmNovel()
            novel.novelID = id
            novel.url = id
            try realm.write { realm.add(novel) }
            defer {
                RealmStoryBulk.SearchAllStoryBulkFor(realm: realm, novelID: id) { bulk in
                    if let path = bulk.storyListAsset?.filePath { try? FileManager.default.removeItem(at: path) }
                }
            }
            try body(realm, novel, id)
        }
    }

    func testDiagnosticActionAttachesOnlyTheSavedIncident() throws {
        let id = "https://example.invalid/private-title?token=secret-example"
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let diagnostic = NovelDownloadWriteDiagnostic(error: RealmStoryBulk.DownloadWriteError.missingPredecessor(100),
            occurredAt: date)
        let action = try XCTUnwrap(diagnostic.logAction(novelID: id))
        let saved = try JSONDecoder().decode(AppInformationLogAction.self, from: JSONEncoder().encode(action))
        let decoded = try XCTUnwrap(NovelDownloadWriteDiagnostic.from(action: saved))
        XCTAssertEqual(decoded, diagnostic)
        XCTAssertNotNil(saved.helpText)
        XCTAssertEqual(decoded.chapter, 100)
        let attachment = try decoded.attachment()
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: attachment) as? [String: Any])
        XCTAssertEqual(Set(json.keys), Set(["formatVersion", "occurredAt", "appVersion", "appBuild", "osVersion",
                                           "iCloudSyncEnabled", "reason", "chapter", "backtrace", "system"]))
        XCTAssertEqual(decoded.formatVersion, 2)
        XCTAssertFalse(try XCTUnwrap(decoded.backtrace).isEmpty)
        XCTAssertNotNil(decoded.system?["hardwareModel"])
        XCTAssertNotNil(decoded.system?["executableUUID"])
        XCTAssertTrue(NovelDownloadWriteDiagnostic.mailBody(for: saved).hasSuffix(id))
        XCTAssertNotEqual(diagnostic.localDedupeKey(novelID: id), diagnostic.localDedupeKey(novelID: "https://example.invalid/another-novel"))
        XCTAssertFalse(String(decoding: attachment, as: UTF8.self).contains("secret-example"))
        XCTAssertFalse(String(decoding: attachment, as: UTF8.self).contains("example.invalid"))

        let rawError = NSError(domain: "private-path-example", code: 42,
                               userInfo: [NSLocalizedDescriptionKey: "private body"])
        let failure = NovelDownloadWriteDiagnostic(error: rawError)
        let safe = String(decoding: try failure.attachment(), as: UTF8.self)
        XCTAssertEqual(failure.errorCode, 42)
        XCTAssertFalse(safe.contains("private-path-example"))
        XCTAssertFalse(safe.contains("private body"))
    }

    func testDiagnosticMailOmitsNonWebIDsAndURLCredentials() throws {
        let diagnostic = NovelDownloadWriteDiagnostic(error: RealmStoryBulk.DownloadWriteError.missingPredecessor(100))
        let authored = try XCTUnwrap(diagnostic.logAction(novelID: RealmNovel.CreateUniqueID()))
        XCTAssertNil(authored.payload["novelURL"])
        XCTAssertEqual(NovelDownloadWriteDiagnostic.mailBody(for: authored),
                       NSLocalizedString("NovelDownloader_DiagnosticMail_Body", comment: ""))

        let web = try XCTUnwrap(diagnostic.logAction(novelID: "https://user:password@example.invalid/book?id=2"))
        XCTAssertTrue(NovelDownloadWriteDiagnostic.mailBody(for: web).hasSuffix("https://example.invalid/book?id=2"))
        XCTAssertFalse(NovelDownloadWriteDiagnostic.mailBody(for: web).contains("user:password"))
    }

    func testLegacyDiagnosticMailDropsSavedFingerprint() throws {
        let legacyJSON = #"{"formatVersion":1,"occurredAt":"2023-11-14T22:13:20Z","appVersion":"2.15.0","appBuild":"2.15.1","osVersion":"test","iCloudSyncEnabled":true,"novelFingerprint":"old-fingerprint","reason":"missingPredecessor","chapter":100}"#
        let action = AppInformationLogAction(title: "Legacy diagnostic", actionType: NovelDownloadWriteDiagnostic.actionType,
                                             payload: ["diagnostic": AnyCodable(legacyJSON)])
        let diagnostic = try XCTUnwrap(NovelDownloadWriteDiagnostic.from(action: action))
        XCTAssertEqual(diagnostic.chapter, 100)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: diagnostic.attachment()) as? [String: Any])
        XCTAssertNil(json["novelFingerprint"])
        XCTAssertEqual(NovelDownloadWriteDiagnostic.mailBody(for: action),
                       NSLocalizedString("NovelDownloader_DiagnosticMail_Body", comment: ""))
    }

    func testDiagnosticShowsCloudReplacementBeforeTheMissingPredecessor() throws {
        try withFixture { realm, _, id in
            try realm.write {
                _ = RealmStoryBulk.SetStoryArrayWith_new2(realm: realm, novelID: id,
                    storyArray: (1...299).map { story($0, id) })
            }
            let bulk = try XCTUnwrap(RealmStoryBulk.SearchStoryBulkWith(realm: realm, novelID: id, chapterNumber: 299))
            let oldLocalFile = try XCTUnwrap(bulk.storyListAsset?.filePath)
            defer { try? FileManager.default.removeItem(at: oldLocalFile) }
            let remoteFixture = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: remoteFixture) }
            let remoteStories = (201...299).map { story($0, id, content: "body-must-not-leave-device") }
            let bytes = try XCTUnwrap(NiftyUtility.compress(data: JSONEncoder().encode(remoteStories)))
            try bytes.write(to: remoteFixture)

            let trace = NovelDownloadDiagnosticTrace()
            trace.add(.init("updateStart", ["continuousLast": 299]))
            let pool = StoryBulkWritePool(novelID: id, diagnosticTrace: trace)
            pool.storyArray = [story(300, id)]
            try pool.Flush()
            let other = "https://elsewhere.invalid/other-book-secret"
            NovelDownloadDiagnosticTrace.recordSyncEvent(novelID: other, event: .init("unrelatedBookMarker", ["first": 87654]))
            let sync = StoryBulkDiagnosticSyncObject(configuration: realm.configuration)
            let incoming = bulk.record
            incoming["storyListAsset"] = CKAsset(fileURL: remoteFixture)
            try sync.apply(record: incoming)
            realm.refresh()

            pool.storyArray = [story(301, id)]
            XCTAssertThrowsError(try pool.Flush()) { error in
                let report = NovelDownloadWriteDiagnostic(error: error, novelID: id, trace: trace)
                let action = report.logAction(novelID: id)
                guard let action = action, let saved = NovelDownloadWriteDiagnostic.from(action: action),
                      let snapshot = saved.evidence else { return XCTFail("Missing diagnostic action/evidence") }
                XCTAssertEqual(saved.chapter, 300)
                XCTAssertEqual(snapshot.start?.numbers["continuousLast"], 299)
                let predecessor = snapshot.events.first { $0.kind == "predecessorCheck" }
                XCTAssertEqual(predecessor?.numbers["chapter"], 299)
                XCTAssertEqual(predecessor?.numbers["attempted"], 300)
                XCTAssertEqual(predecessor?.status, "readFromAsset")
                let postCommit = snapshot.events.first { $0.kind == "postCommitReadBack" }
                XCTAssertEqual(postCommit?.status, "matchesWrite")
                XCTAssertEqual(postCommit?.chapters?.last, 300)
                let latestRead = snapshot.events.last { $0.kind == "bulkRead" && $0.numbers["first"] == 201 }
                XCTAssertEqual(latestRead?.chapters?.last, 299)
                XCTAssertNotEqual(latestRead?.numbers["assetRevision"], postCommit?.numbers["assetRevision"])
                if let before = postCommit?.uptime, let applied = snapshot.cloudEvents.last?.uptime,
                   let after = latestRead?.uptime {
                    XCTAssertLessThanOrEqual(before, applied)
                    XCTAssertLessThanOrEqual(applied, after)
                } else { XCTFail("Missing timestamps for the local read / remote apply / local read") }
                XCTAssertEqual(snapshot.cloudEvents.map(\.status), ["started", "applied"])
                XCTAssertEqual(snapshot.cloudEvents.last?.numbers["assetBytes"], bytes.count)
                let failure = snapshot.events.last { $0.kind == "missingPredecessor" }
                XCTAssertEqual(failure?.numbers["attempted"], 301)
                XCTAssertEqual(failure?.chapters, Array(201...299))
                XCTAssertFalse(snapshot.failureBacktrace?.isEmpty ?? true)
                let json = (try? saved.attachment()).map { String(decoding: $0, as: UTF8.self) } ?? ""
                for secret in [id, other, remoteFixture.lastPathComponent, "body-must-not-leave-device", "unrelatedBookMarker"] {
                    XCTAssertFalse(json.contains(secret))
                }
            }
            XCTAssertEqual(RealmStoryBulk.GetAllChapterNumberFor(realm: realm, novelID: id).flatMap { $0 }, Array(1...299))
        }
    }

    func testPostCommitDiagnosticsSampleFirstAndBoundariesWithoutLosingCommitTrail() throws {
        try withFixture { realm, _, id in
            try realm.write {
                _ = RealmStoryBulk.SetStoryArrayWith_new2(realm: realm, novelID: id,
                    storyArray: (1...296).map { story($0, id) })
            }
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let trace = NovelDownloadDiagnosticTrace(history: NovelDownloadAppendHistory(directory: directory))
            let pool = StoryBulkWritePool(novelID: id, diagnosticTrace: trace)
            for chapter in 297...302 {
                pool.storyArray = [story(chapter, id)]
                try pool.Flush()
            }
            let events = NovelDownloadDiagnosticTrace.snapshot(novelID: id, trace: trace).events
            let saved = events.filter { $0.kind == "flushCommitted" }
            let readBacks = events.filter { $0.kind == "postCommitReadBack" }
            XCTAssertEqual(saved.compactMap { $0.numbers["lastAdded"] }, Array(297...302))
            XCTAssertEqual(saved.compactMap { $0.numbers["readBackNotSampledCount"] }, [0, 1, 1, 0, 0, 1])
            XCTAssertEqual(readBacks.compactMap { $0.chapters?.last }, [297, 300, 301])
            XCTAssertTrue(readBacks.allSatisfy { $0.status == "matchesWrite" })
            for sample in readBacks {
                let commit = try XCTUnwrap(saved.first { $0.numbers["lastAdded"] == sample.chapters?.last })
                XCTAssertLessThanOrEqual(commit.uptime, sample.uptime)
            }
            XCTAssertEqual(RealmStoryBulk.GetAllChapterNumberFor(realm: realm, novelID: id).flatMap { $0 }, Array(1...302))
        }
    }

    func testPostCommitDiagnosticsSkipLargeExpectedAndActualFiles() throws {
        try withFixture { realm, _, id in
            let limit = NovelDownloadDiagnosticTrace.maxSampleBytes
            let tooLarge = Data(repeating: 1, count: limit + 1)
            let expectedLarge = RealmStoryBulk.DownloadAssetWrite(first: 1, savedBytes: tooLarge, chapters: [1])
            XCTAssertEqual(expectedLarge.readBack(realm: realm, novelID: id).status, "sizeLimit")
            try realm.write {
                _ = RealmStoryBulk.SetStoryArrayWith_new2(realm: realm, novelID: id, storyArray: [story(1, id)])
            }
            let bulk = try XCTUnwrap(RealmStoryBulk.SearchStoryBulkWith(realm: realm, novelID: id, chapterNumber: 1))
            let path = try XCTUnwrap(bulk.storyListAsset?.filePath)
            defer { try? FileManager.default.removeItem(at: path) }
            let expected = try Data(contentsOf: path)
            try tooLarge.write(to: path, options: .atomic)
            let result = RealmStoryBulk.DownloadAssetWrite(first: 1, savedBytes: expected, chapters: [1])
                .readBack(realm: realm, novelID: id)
            XCTAssertEqual(result.status, "sizeLimit")
            XCTAssertEqual(result.numbers["observedBytesAtLeast"], limit + 1)
            XCTAssertNil(result.numbers["assetRevision"])
        }
    }

    func testDiagnosticAttachesPreviousActualAddsFromDiskEvenAfterNewCommit() throws {
        try withFixture { realm, _, id in
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let history = NovelDownloadAppendHistory(directory: directory)
            let previous = NovelDownloadDiagnosticTrace(history: history)
            previous.loadPrevious(novelID: id)
            previous.add(.init("updateStart", ["continuousLast": 298]))
            try realm.write {
                _ = RealmStoryBulk.SetStoryArrayWith_new2(realm: realm, novelID: id,
                    storyArray: (1...298).map { story($0, id) })
            }
            let initialPool = StoryBulkWritePool(novelID: id, diagnosticTrace: previous)
            // 298 was already there: only 299 and 300 should be recorded as added.
            initialPool.storyArray = (298...300).map { story($0, id, content: "private-excerpt-for-test") }
            try initialPool.Flush()
            previous.saveCheckpoint(novelID: id, ending: "finished")
            let expected = try XCTUnwrap(history.previous(novelID: id)) // Also drains the disk-write queue.
            XCTAssertEqual(expected.addedRanges, [.init(first: 299, last: 300)])
            XCTAssertEqual(expected.addedChapterCount, 2)
            XCTAssertEqual(expected.recentCommits.last?.chapters, [299, 300])
            XCTAssertNil(history.previous(novelID: "unrelated-\(id)"))

            let reopened = NovelDownloadAppendHistory(directory: directory)
            let current = NovelDownloadDiagnosticTrace(history: reopened)
            current.loadPrevious(novelID: id)
            let nextPool = StoryBulkWritePool(novelID: id, diagnosticTrace: current)
            nextPool.storyArray = [story(301, id)]
            try nextPool.Flush()
            current.saveCheckpoint(novelID: id)
            XCTAssertEqual(reopened.previous(novelID: id)?.addedRanges, [.init(first: 301, last: 301)])

            let report = NovelDownloadWriteDiagnostic(error: RealmStoryBulk.DownloadWriteError.missingPredecessor(302),
                novelID: id, trace: current)
            let attachment = try report.attachment()
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let saved = try decoder.decode(NovelDownloadWriteDiagnostic.self, from: attachment)
            XCTAssertEqual(saved.evidence?.previousUpdateWithAdditions?.addedRanges, [.init(first: 299, last: 300)])
            XCTAssertEqual(saved.evidence?.previousUpdateWithAdditions?.start?.numbers["continuousLast"], 298)
            XCTAssertEqual(saved.evidence?.previousUpdateWithAdditions?.end?.status, "finished")
            XCTAssertEqual(saved.evidence?.previousUpdateWithAdditions?.recentReadBacks?.last?.chapters?.last, 300)
            XCTAssertNil(saved.evidence?.previousUpdateWithAdditions?.recentReadBacks?.last?.numbers["assetRevision"])
            let text = String(decoding: attachment, as: UTF8.self)
            let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            XCTAssertFalse(text.contains(id))
            XCTAssertFalse(text.contains("private-excerpt-for-test"))
            XCTAssertFalse(text.contains(try XCTUnwrap(files.first)))
        }
    }

    func testNoOpUpdateDoesNotErasePreviousAddedChapters() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let id = UUID().uuidString
        let history = NovelDownloadAppendHistory(directory: directory)
        let previous = NovelDownloadDiagnosticTrace(history: history)
        previous.didCommit(novelID: id, added: [17], pendingCount: 1)
        let recent = NovelDownloadDiagnosticTrace(history: history)
        recent.loadPrevious(novelID: id)
        recent.didCommit(novelID: id, added: [], pendingCount: 1)
        recent.saveCheckpoint(novelID: id)
        XCTAssertEqual(history.previous(novelID: id)?.addedRanges, [.init(first: 17, last: 17)])
    }

    func testDiagnosticKeepsInitialObservationAndCountsAfterTraceRollsOver() throws {
        let id = UUID().uuidString
        let trace = NovelDownloadDiagnosticTrace()
        trace.add(.init("updateStart", ["continuousLast": 900]))
        for index in 1...250 { trace.add(.init("fetchStart", ["chapter": index])) }
        let snapshot = NovelDownloadDiagnosticTrace.snapshot(novelID: id, trace: trace)
        XCTAssertEqual(snapshot.start?.numbers["continuousLast"], 900)
        XCTAssertEqual(snapshot.updateEventCounts["fetchStart"], 250)
        XCTAssertLessThanOrEqual(snapshot.events.count, 96)
        XCTAssertEqual(snapshot.events.count + snapshot.discardedUpdateEvents, 250)
        XCTAssertEqual(snapshot.events.last?.numbers["chapter"], 250)
    }

    func testDiagnosticDistinguishesMissingPriorRecordFromDeletedAndUnreadable() throws {
        try withFixture { realm, _, id in
            func observations() throws -> [NovelDownloadDiagnosticEvent] {
                var events: [NovelDownloadDiagnosticEvent] = []
                XCTAssertThrowsError(try realm.write {
                    _ = try RealmStoryBulk.appendDownloadedStories(realm: realm, novelID: id,
                        stories: [story(101, id)], observe: { events.append($0) })
                })
                return events
            }
            XCTAssertEqual(try observations().first { $0.numbers["first"] == 1 }?.status, "noRecord")
            try realm.write {
                _ = RealmStoryBulk.SetStoryArrayWith_new2(realm: realm, novelID: id, storyArray: [story(1, id)])
            }
            let bulk = try XCTUnwrap(RealmStoryBulk.SearchStoryBulkWith(realm: realm, novelID: id, chapterNumber: 1))
            let file = try XCTUnwrap(bulk.storyListAsset?.filePath)
            defer { try? FileManager.default.removeItem(at: file) }
            try realm.write { bulk.isDeleted = true }
            XCTAssertEqual(try observations().first { $0.numbers["first"] == 1 }?.status, "markedDeleted")
            try realm.write { bulk.isDeleted = false }
            try FileManager.default.removeItem(at: file)
            let failedRead = try observations().first { $0.kind == "bulkReadFailed" }
            XCTAssertEqual(failedRead?.status, "fileReadFailed")
            XCTAssertEqual(failedRead?.numbers["fileExistsAfterRead"], 0)
            try Data([0xFF]).write(to: file)
            XCTAssertEqual(try observations().first { $0.kind == "bulkReadFailed" }?.status, "decompressionFailed")
        }
    }

    func testRepeatedReportKeepsLatestAttachment() throws {
        let oldAction = AppInformationLogAction(title: "old", actionType: "test", payload: [:])
        let newAction = AppInformationLogAction(title: "latest", actionType: "test", payload: [:])
        let log = AppInformationLog(message: "fixture", date: Date(), appendix: [:], isForDebug: false,
                                   file: "", line: 0, function: "", actions: [oldAction])
        let merged = log.appendingOccurrence(date: Date(), updatedActions: [newAction])
        XCTAssertEqual(merged.actions?.first?.title, "latest")
        XCTAssertEqual(merged.occurrenceCount, 2)
    }

    func testLegacyLogActionDecodesWithoutHelpText() throws {
        let json = Data(#"{"title":"Earlier action","actionType":"openNovelImportSetting","payload":{"siteInfoId":"fixture"}}"#.utf8)
        let action = try JSONDecoder().decode(AppInformationLogAction.self, from: json)
        XCTAssertNil(action.helpText)
        XCTAssertNil(NovelDownloadWriteDiagnostic.from(action: action))
    }

    func testReadableBoundaryAndBufferedPredecessor() throws {
        try withFixture { realm, _, id in
            try realm.write {
                _ = RealmStoryBulk.SetStoryArrayWith_new2(realm: realm, novelID: id,
                    storyArray: (1...99).map { story($0, id) })
                let added = try RealmStoryBulk.appendDownloadedStories(realm: realm, novelID: id,
                    stories: [story(101, id), story(100, id)])
                XCTAssertEqual(added.map(\.chapterNumber), [100, 101])
            }
            XCTAssertEqual(RealmStoryBulk.GetAllChapterNumberFor(realm: realm, novelID: id).flatMap { $0 }, Array(1...101))
        }
    }

    func testMissingPredecessorDoesNotWriteAnyOfTheBatch() throws {
        try withFixture { realm, _, id in
            try realm.write {
                _ = RealmStoryBulk.SetStoryArrayWith_new2(realm: realm, novelID: id, storyArray: (1...98).map { story($0, id) })
            }
            XCTAssertThrowsError(try realm.write {
                _ = try RealmStoryBulk.appendDownloadedStories(realm: realm, novelID: id,
                    stories: [story(99, id), story(101, id)])
            }) { error in
                guard case RealmStoryBulk.DownloadWriteError.missingPredecessor(100) = error else {
                    return XCTFail("Unexpected error: \(error)")
                }
            }
            XCTAssertEqual(RealmStoryBulk.GetAllChapterNumberFor(realm: realm, novelID: id).flatMap { $0 }, Array(1...98))
        }
    }

    func testFillReadableGapAndKeepExistingContent() throws {
        try withFixture { realm, _, id in
            try realm.write {
                _ = RealmStoryBulk.SetStoryArrayWith_new2(realm: realm, novelID: id,
                    storyArray: [1, 2, 3, 6].map { story($0, id) })
                let added = try RealmStoryBulk.appendDownloadedStories(realm: realm, novelID: id,
                    stories: [story(4, id), story(5, id), story(6, id, content: "replacement"), story(7, id)])
                XCTAssertEqual(added.map(\.chapterNumber), [4, 5, 7])
            }
            XCTAssertEqual(RealmStoryBulk.GetAllChapterNumberFor(realm: realm, novelID: id).flatMap { $0 }, Array(1...7))
            XCTAssertEqual(RealmStoryBulk.SearchStoryWith(realm: realm, novelID: id, chapterNumber: 6)?.content, "fixture 6")
        }
    }

    func testUnreadableTailStopsUpdateWithoutResettingMetadataAndCanRetry() throws {
        try withFixture { realm, novel, id in
            let previousDate = Date(timeIntervalSince1970: 1_700_000_000)
            try realm.write {
                let stories = (1...200).map { story($0, id) }
                _ = RealmStoryBulk.SetStoryArrayWith_new2(realm: realm, novelID: id, storyArray: stories)
                novel.m_lastChapterStoryID = stories.last!.storyID
                novel.lastDownloadDate = previousDate
            }
            let bulk = try XCTUnwrap(RealmStoryBulk.SearchStoryBulkWith(realm: realm, novelID: id, chapterNumber: 200))
            let file = try XCTUnwrap(bulk.storyListAsset?.filePath)
            let original = try Data(contentsOf: file)
            let corrupt = Data([0xFF])
            try corrupt.write(to: file)
            defer { try? original.write(to: file) }

            NovelSpeakerUtility.CheckAndRecoverStoryCountWith(realm: realm, novel: novel)
            let wasStopped = NovelDownloadQueue.shared.isDownloadStop
            NovelDownloadQueue.shared.isDownloadStop = false
            defer { NovelDownloadQueue.shared.isDownloadStop = wasStopped }
            var failure: String?
            NovelDownloader.startDownload(novelID: id, fetcher: StoryFetcher(),
                successAction: { _, _ in XCTFail("Update reported success for unreadable tail") },
                failedAction: { _, _, message in failure = message })
            XCTAssertNotNil(failure)
            XCTAssertEqual(novel.lastChapterNumber, 200)
            XCTAssertEqual(novel.lastDownloadDate, previousDate)
            XCTAssertTrue(novel.downloadDateArray.isEmpty)
            XCTAssertEqual(try Data(contentsOf: file), corrupt)

            // 同じバルクへの保存でも、読めない本文を新しい1話で上書きしない。
            XCTAssertThrowsError(try realm.write {
                _ = try RealmStoryBulk.appendDownloadedStories(realm: realm, novelID: id, stories: [story(199, id)])
            })
            XCTAssertEqual(try Data(contentsOf: file), corrupt)
            let pool = StoryBulkWritePool(novelID: id)
            pool.storyArray = [story(201, id)]
            XCTAssertThrowsError(try pool.Flush())
            XCTAssertEqual(novel.lastChapterNumber, 200)
            XCTAssertEqual(novel.lastDownloadDate, previousDate)
            XCTAssertTrue(novel.downloadDateArray.isEmpty)

            try original.write(to: file)
            try pool.Flush()
            XCTAssertEqual(novel.lastChapterNumber, 201)
            XCTAssertEqual(RealmStoryBulk.GetAllChapterNumberFor(realm: realm, novelID: id).flatMap { $0 }, Array(1...201))
        }
    }
}
