//
//  VoicevoxSynthesisSchedulerTest.swift
//  NovelSpeakerTests
//
//  一本の待ち行列(VoicevoxSynthesisScheduler)の性質のテスト。
//
//  合成の実体を偽物(SchedulerFakeEngine)に差し替えてあるので、
//  VOICEVOX 本体もモデルも要らず、数秒で回る。
//  以前は「端末が冷えるのを待って30分読み上げさせ、貯金が伸びるかを見る」
//  以外に確かめる手段が無かった性質を、ここで固定する。
//

import XCTest
import UIKit
@testable import NovelSpeaker

/// 指名された本文の合成を、開けてもらえるまで進めない偽エンジン。
/// 「合成中にほかの要求が積まれた」という状況を作るために使う。
private final class SchedulerFakeEngine: VoicevoxSynthesisEngine, @unchecked Sendable {
    private let lock = NSLock()
    private var startedTexts: [String] = []
    private var gatedTexts: Set<String> = []
    private var gateContinuations: [String: [CheckedContinuation<Void, Never>]] = [:]
    /// 本文 → 投げるエラー(登録されていれば合成失敗にする)。
    private var errors: [String: Error] = [:]
    /// 出来事の記録(合成の開始と、置き場所への書き込みの順序を確かめる用)。
    let events = SchedulerEventLog()

    var synthesizedTexts: [String] {
        lock.lock()
        defer { lock.unlock() }
        return startedTexts
    }

    func gate(text: String) {
        lock.lock()
        gatedTexts.insert(text)
        lock.unlock()
    }

    func openGate(text: String) {
        lock.lock()
        gatedTexts.remove(text)
        let waiting = gateContinuations.removeValue(forKey: text) ?? []
        lock.unlock()
        for continuation in waiting {
            continuation.resume()
        }
    }

    func fail(text: String, with error: Error) {
        lock.lock()
        errors[text] = error
        lock.unlock()
    }

    func synthesizeBlock(text: String, styleId: UInt32) async throws -> Data {
        lock.lock()
        startedTexts.append(text)
        let isGated = gatedTexts.contains(text)
        lock.unlock()
        events.append("synthesize:\(text)")
        if isGated {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.lock()
                if gatedTexts.contains(text) {
                    gateContinuations[text, default: []].append(continuation)
                    lock.unlock()
                } else {
                    lock.unlock()
                    continuation.resume()
                }
            }
        }
        lock.lock()
        let error = errors[text]
        lock.unlock()
        if let error = error { throw error }
        return Data("wav:\(text)".utf8)
    }
}

private final class SchedulerEventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var eventsUnsafe: [String] = []
    func append(_ event: String) {
        lock.lock()
        eventsUnsafe.append(event)
        lock.unlock()
    }
    var events: [String] {
        lock.lock()
        defer { lock.unlock() }
        return eventsUnsafe
    }
}

/// メモリ層・ディスク層の偽物。
private final class SchedulerFakeStores: @unchecked Sendable {
    private let lock = NSLock()
    private var memoryUnsafe: [String: Data] = [:]
    private var diskUnsafe: [String: Data] = [:]
    private var diskDestinationsUnsafe: [String: VoicevoxSynthesisScheduler.FillDestination?] = [:]
    private var unobservedErrorsUnsafe: [String] = []
    let events: SchedulerEventLog

    init(events: SchedulerEventLog = SchedulerEventLog()) {
        self.events = events
    }

    func putMemory(key: String, data: Data) {
        lock.lock(); memoryUnsafe[key] = data; lock.unlock()
    }
    func putDisk(key: String, data: Data) {
        lock.lock(); diskUnsafe[key] = data; lock.unlock()
    }
    var disk: [String: Data] {
        lock.lock(); defer { lock.unlock() }
        return diskUnsafe
    }
    var memory: [String: Data] {
        lock.lock(); defer { lock.unlock() }
        return memoryUnsafe
    }
    func diskDestination(key: String) -> VoicevoxSynthesisScheduler.FillDestination? {
        lock.lock(); defer { lock.unlock() }
        return diskDestinationsUnsafe[key] ?? nil
    }
    var unobservedErrors: [String] {
        lock.lock(); defer { lock.unlock() }
        return unobservedErrorsUnsafe
    }

    var storage: VoicevoxSynthesisScheduler.Storage {
        return VoicevoxSynthesisScheduler.Storage(
            peekMemory: { [self] request in
                lock.lock(); defer { lock.unlock() }
                return memoryUnsafe[request.key]
            },
            peekDisk: { [self] request, _ in
                lock.lock(); defer { lock.unlock() }
                return diskUnsafe[request.key]
            },
            isOnDisk: { [self] request, _ in
                lock.lock(); defer { lock.unlock() }
                return diskUnsafe[request.key] != nil
            },
            storeToMemory: { [self] request, data in
                lock.lock(); memoryUnsafe[request.key] = data; lock.unlock()
                events.append("storeMemory:\(request.text)")
            },
            storeToDisk: { [self] request, data, destination in
                lock.lock()
                diskUnsafe[request.key] = data
                diskDestinationsUnsafe[request.key] = destination
                lock.unlock()
                events.append("storeDisk:\(request.text)")
            },
            onUnobservedError: { [self] request, _ in
                lock.lock(); unobservedErrorsUnsafe.append(request.text); lock.unlock()
            }
        )
    }
}

class VoicevoxSynthesisSchedulerTest: XCTestCase {

    private var engine: SchedulerFakeEngine!
    private var stores: SchedulerFakeStores!
    private var scheduler: VoicevoxSynthesisScheduler!

    override func setUp() {
        super.setUp()
        engine = SchedulerFakeEngine()
        stores = SchedulerFakeStores(events: engine.events)
        scheduler = VoicevoxSynthesisScheduler(engine: engine, storage: stores.storage)
    }

    private func request(_ text: String, styleId: UInt32 = 1) -> VoicevoxSynthesisScheduler.Request {
        return VoicevoxSynthesisScheduler.Request(key: "\(styleId)::\(text)", text: text, styleId: styleId)
    }

    private func fillDestination(isPermanent: Bool = false) -> VoicevoxSynthesisScheduler.FillDestination {
        return VoicevoxSynthesisScheduler.FillDestination(novelID: "novel", chapterNumber: 1, isPermanent: isPermanent)
    }

    /// 条件が満たされるまで待つ(最大2秒)。
    private func waitUntil(timeoutSeconds: Double = 2.0, _ condition: @escaping () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func testInFlightFillCannotRecreateExplicitlyDeletedAudio() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("DeleteInFlight-" + UUID().uuidString)
        let disk = VoicevoxDiskCacheStore(rootDirectory: folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        let engine = SchedulerFakeEngine()
        engine.gate(text: "delayed")
        let storage = VoicevoxSynthesisScheduler.Storage(
            peekMemory: { _ in nil }, peekDisk: { _, _ in nil }, isOnDisk: { _, _ in false },
            storeToMemory: { _, _ in },
            storeToDisk: { request, wav, destination in
                guard let d = destination else { return }
                try? disk.store(novelID: d.novelID, chapterNumber: d.chapterNumber, key: request.key, data: wav, durationSeconds: 1,
                                area: d.isPermanent ? .permanent : .temporary, expectedWriteGeneration: request.diskWriteGeneration)
            }, onUnobservedError: { _, _ in })
        let scheduler = VoicevoxSynthesisScheduler(engine: engine, storage: storage)
        var queued = request("delayed")
        queued.diskWriteGeneration = disk.writeGeneration
        let queuedRequest = queued
        let destination = fillDestination(isPermanent: true)
        let task = Task { try await scheduler.resultForBackgroundFill(request: queuedRequest, destination: destination) }
        await waitUntil { engine.synthesizedTexts.contains("delayed") }
        XCTAssertTrue(engine.synthesizedTexts.contains("delayed"))
        disk.removeAll()
        task.cancel() // Native work may finish even after its caller is cancelled.
        engine.openGate(text: "delayed")
        _ = try? await task.value
        await scheduler.waitUntilDrained()
        XCTAssertEqual(disk.totalSummary().entryCount, 0)
        XCTAssertEqual(disk.temporaryTotalSummary().entryCount, 0)
    }

    // MARK: - 二度合成しない(今回の不具合そのもの)

    /// 同じ鍵を、先行合成・再生・作り足しの三者が同時に欲しがっても、合成は一度だけ。
    /// 実機では二者(先行合成と作り足し)の重なりだけで合成の半分が二度手間になっていた。
    func testSameKeyRequestedByEveryoneIsSynthesizedOnlyOnce() async throws {
        // 別の合成で行列を塞いでおいて、その間に三者から同じ鍵を要求する。
        engine.gate(text: "先客")
        scheduler.enqueuePrefetch(blockIndex: 0, request: request("先客"))
        await waitUntil { self.engine.synthesizedTexts.contains("先客") }

        let target = request("三者が欲しがるブロック")
        scheduler.enqueuePrefetch(blockIndex: 1, request: target)
        async let playbackData = scheduler.resultForPlayback(request: target)
        async let fillData = scheduler.resultForBackgroundFill(request: target, destination: fillDestination())
        await waitUntil { self.scheduler.isPlaybackSynthesisPending }

        engine.openGate(text: "先客")
        let playback = try await playbackData
        let fill = try await fillData

        XCTAssertEqual(playback, Data("wav:三者が欲しがるブロック".utf8))
        XCTAssertEqual(fill, playback, "全員が同じ結果を受け取るべき")
        XCTAssertEqual(engine.synthesizedTexts.filter { $0 == "三者が欲しがるブロック" }.count, 1,
                       "同じ鍵は一度しか合成されないべき")
    }

    /// 合成が終わった物は、ディスクへ置き終わるまでが1件の仕事。
    /// 次の合成は、その置き終わりの後にしか始まらない
    /// (「作り終えたのに、まだどこにも見えない」隙があると、その間に
    ///  同じ物がもう一度作られる。実機で合成の3〜5割がこれだった)。
    func testDiskStoreCompletesBeforeNextSynthesisStarts() async throws {
        engine.gate(text: "一つ目")
        scheduler.enqueuePrefetch(blockIndex: 0, request: request("一つ目"))
        await waitUntil { self.engine.synthesizedTexts.contains("一つ目") }
        scheduler.enqueuePrefetch(blockIndex: 1, request: request("二つ目"))
        engine.openGate(text: "一つ目")

        await waitUntil { self.stores.disk.keys.contains(self.request("二つ目").key) }
        let events = engine.events.events
        guard let storeFirst = events.firstIndex(of: "storeDisk:一つ目"),
              let synthesizeSecond = events.firstIndex(of: "synthesize:二つ目") else {
            XCTFail("期待した出来事が記録されていない: \(events)")
            return
        }
        XCTAssertLessThan(storeFirst, synthesizeSecond,
                          "一つ目の置き終わりの前に二つ目の合成が始まっている(見えない隙がある): \(events)")
    }

    // MARK: - 優先度

    /// 再生が今必要としている物は、積まれている先行合成・作り足しを追い越す。
    func testPlaybackRequestOvertakesPrefetchAndFill() async throws {
        engine.gate(text: "先客")
        scheduler.enqueuePrefetch(blockIndex: 0, request: request("先客"))
        await waitUntil { self.engine.synthesizedTexts.contains("先客") }

        scheduler.enqueuePrefetch(blockIndex: 5, request: request("先行合成"))
        async let fillData = scheduler.resultForBackgroundFill(request: request("作り足し"), destination: fillDestination())
        async let playbackData = scheduler.resultForPlayback(request: request("再生が今欲しい物"))
        await waitUntil { self.scheduler.isPlaybackSynthesisPending }

        engine.openGate(text: "先客")
        _ = try await playbackData
        _ = try await fillData
        await waitUntil { self.engine.synthesizedTexts.count >= 4 }

        let order = engine.synthesizedTexts
        XCTAssertEqual(order.first, "先客")
        XCTAssertEqual(order.dropFirst().first, "再生が今欲しい物", "再生に必要な物が最優先のはず: \(order)")
        XCTAssertEqual(order.last, "作り足し", "作り足しは最後のはず: \(order)")
    }

    /// 先行合成は再生位置に近い物から合成される。
    func testPrefetchRunsInBlockIndexOrder() async throws {
        engine.gate(text: "先客")
        scheduler.enqueuePrefetch(blockIndex: 0, request: request("先客"))
        await waitUntil { self.engine.synthesizedTexts.contains("先客") }

        scheduler.enqueuePrefetch(blockIndex: 7, request: request("遠い"))
        scheduler.enqueuePrefetch(blockIndex: 3, request: request("近い"))
        scheduler.enqueuePrefetch(blockIndex: 5, request: request("中くらい"))
        engine.openGate(text: "先客")

        await waitUntil { self.engine.synthesizedTexts.count >= 4 }
        XCTAssertEqual(engine.synthesizedTexts, ["先客", "近い", "中くらい", "遠い"])
    }

    /// 追い越された(もう再生されない)先行合成の予約は捨てられる。
    func testOvertakenPrefetchIsDropped() async throws {
        engine.gate(text: "先客")
        scheduler.enqueuePrefetch(blockIndex: 0, request: request("先客"))
        await waitUntil { self.engine.synthesizedTexts.contains("先客") }

        scheduler.enqueuePrefetch(blockIndex: 3, request: request("追い越される"))
        scheduler.enqueuePrefetch(blockIndex: 8, request: request("まだ先"))
        scheduler.setPlaybackIndex(5)
        engine.openGate(text: "先客")

        await waitUntil { self.engine.synthesizedTexts.contains("まだ先") }
        XCTAssertFalse(engine.synthesizedTexts.contains("追い越される"),
                       "再生位置より手前の予約は合成されないべき")
    }

    // MARK: - 積み過ぎ防止

    /// 先行合成の予約は上限を超えて積めず、超える時は一番遠い物が押し出される。
    func testPrefetchCapacityEvictsFarthest() async throws {
        engine.gate(text: "先客")
        scheduler.enqueuePrefetch(blockIndex: 0, request: request("先客"))
        await waitUntil { self.engine.synthesizedTexts.contains("先客") }

        // 上限は4。5件目に近い物を積むと、一番遠い物が押し出される。
        scheduler.enqueuePrefetch(blockIndex: 11, request: request("ブロック11"))
        scheduler.enqueuePrefetch(blockIndex: 12, request: request("ブロック12"))
        scheduler.enqueuePrefetch(blockIndex: 13, request: request("ブロック13"))
        scheduler.enqueuePrefetch(blockIndex: 14, request: request("ブロック14"))
        let enqueuedNear = scheduler.enqueuePrefetch(blockIndex: 10, request: request("ブロック10"))
        let rejectedFar = scheduler.enqueuePrefetch(blockIndex: 15, request: request("ブロック15"))
        XCTAssertTrue(enqueuedNear, "近い予約は(遠い物を押し出して)積めるべき")
        XCTAssertFalse(rejectedFar, "満杯の時、一番遠い予約より更に遠い物は積めないべき")

        engine.openGate(text: "先客")
        await waitUntil { self.engine.synthesizedTexts.count >= 5 }
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(engine.synthesizedTexts.contains("ブロック14"), "一番遠い物が押し出されるべき")
        XCTAssertFalse(engine.synthesizedTexts.contains("ブロック15"))
        XCTAssertTrue(engine.synthesizedTexts.contains("ブロック10"))
    }

    // MARK: - 既に出来ている物は作らない

    /// 既にディスクに置いてある物の先行合成予約は、合成せずに済ませる。
    func testPrefetchForBlockAlreadyOnDiskDoesNotSynthesize() async throws {
        let target = request("もう出来ている")
        stores.putDisk(key: target.key, data: Data("encoded".utf8))
        scheduler.enqueuePrefetch(blockIndex: 1, request: target)
        // 何も合成されない事の確認なので、少しだけ待ってから見る。
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(engine.synthesizedTexts, [])
    }

    /// メモリに完成品がある物への作り足し要求は、合成せずディスクへ写すだけで済ませる。
    func testFillRequestForMemoryCachedBlockCopiesWithoutSynthesis() async throws {
        let target = request("メモリにある")
        stores.putMemory(key: target.key, data: Data("wav".utf8))
        let data = try await scheduler.resultForBackgroundFill(request: target, destination: fillDestination(isPermanent: true))
        XCTAssertEqual(data, Data("wav".utf8))
        XCTAssertEqual(engine.synthesizedTexts, [], "合成し直す必要は無いはず")
        await waitUntil { self.stores.disk[target.key] != nil }
        XCTAssertEqual(stores.disk[target.key], Data("wav".utf8), "メモリの完成品がディスクへ写されるべき")
        XCTAssertEqual(stores.diskDestination(key: target.key)?.isPermanent, true, "頼まれた置き場所(作成済み)に置くべき")
    }

    func testPostAIFillWaitsForVerifiedDiskCommit() async throws {
        let target=request("事前生成")
        let destination=fillDestination(isPermanent:true)
        _ = try await scheduler.resultForBackgroundFill(request:target,destination:destination,requiresCommit:true)
        XCTAssertNotNil(stores.disk[target.key])
        XCTAssertEqual(stores.diskDestination(key:target.key),destination)
        let memory=request("メモリ経由")
        stores.putMemory(key:memory.key,data:Data("wav".utf8))
        _ = try await scheduler.resultForBackgroundFill(request:memory,destination:destination,requiresCommit:true)
        XCTAssertNotNil(stores.disk[memory.key])
        XCTAssertFalse(engine.synthesizedTexts.contains("メモリ経由"))

        let base=stores.storage
        let failing=VoicevoxSynthesisScheduler(engine:engine,storage:.init(
            peekMemory:base.peekMemory,peekDisk:base.peekDisk,isOnDisk:base.isOnDisk,storeToMemory:base.storeToMemory,
            storeToDisk:{_,_,_ in},onUnobservedError:base.onUnobservedError))
        do {
            _ = try await failing.resultForBackgroundFill(request:request("保存失敗"),destination:destination,requiresCommit:true)
            XCTFail("Unwritten disk entry cannot be acknowledged")
        } catch {
            XCTAssertEqual((error as NSError).code,CocoaError.fileWriteUnknown.rawValue)
        }
    }

    // MARK: - キャンセル

    /// 停止/シークでは、待機中の先行合成の予約だけが捨てられる。
    /// 完成を待っている人(再生・作り足し)は見捨てられない。
    func testCancelPendingPrefetchKeepsWaiters() async throws {
        engine.gate(text: "先客")
        scheduler.enqueuePrefetch(blockIndex: 0, request: request("先客"))
        await waitUntil { self.engine.synthesizedTexts.contains("先客") }

        scheduler.enqueuePrefetch(blockIndex: 5, request: request("捨てられる予約"))
        async let fillData = scheduler.resultForBackgroundFill(request: request("待ち人あり"), destination: fillDestination())
        await waitUntil { self.scheduler.pendingCount >= 2 }
        scheduler.cancelPendingPrefetch()
        engine.openGate(text: "先客")

        let fill = try await fillData
        XCTAssertEqual(fill, Data("wav:待ち人あり".utf8), "待ち人のいる要求はキャンセル後も完成するべき")
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(engine.synthesizedTexts.contains("捨てられる予約"))
    }

    /// キャンセルを跨いで完成した古い先行合成は、メモリ層には置かれない。
    func testPrefetchResultAcrossCancelIsNotStoredToMemory() async throws {
        engine.gate(text: "古い先行合成")
        scheduler.enqueuePrefetch(blockIndex: 1, request: request("古い先行合成"))
        await waitUntil { self.engine.synthesizedTexts.contains("古い先行合成") }
        scheduler.cancelPendingPrefetch()
        engine.openGate(text: "古い先行合成")
        await waitUntil { self.stores.disk[self.request("古い先行合成").key] != nil }
        XCTAssertNil(stores.memory[request("古い先行合成").key],
                     "停止/シークを跨いだ完成品は新しい本文には場所塞ぎでしかない")
    }

    func testPlaybackAdmissionKeepsIdentityForPrefetchAndDemand() async throws {
        actor SessionProbe: VoicevoxSynthesisEngine {
            var sessions: [VoicevoxSynthesisSession?] = []
            func synthesizeBlock(text: String, styleId: UInt32) async throws -> Data { Data([1]) }
            func synthesizeBlock(request: VoicevoxSynthesisScheduler.Request) async throws -> Data {
                sessions.append(request.session)
                return Data([1])
            }
        }
        let probe = SessionProbe()
        let stores = SchedulerFakeStores()
        let queue = VoicevoxSynthesisScheduler(engine: probe, storage: stores.storage)
        let session = VoicevoxSynthesisSession(generation: queue.newSession().generation, playbackID: UUID())
        let prefetch = VoicevoxSynthesisScheduler.Request(key: "prefetch-identity", text: "prefetch", styleId: 1,
            session: session, playbackContext: .init(novelID: "fixture", chapterNumber: 1, blockIndex: 2))
        XCTAssertTrue(queue.enqueuePrefetch(blockIndex: 2, request: prefetch))
        await queue.waitUntilDrained()
        XCTAssertNotNil(stores.memory[prefetch.key])
        let demand = VoicevoxSynthesisScheduler.Request(key: "demand-identity", text: "demand", styleId: 1, session: session)
        _ = try await queue.resultForPlayback(request: demand)
        await queue.waitUntilDrained()
        let sessions = await probe.sessions
        XCTAssertEqual(sessions, [session, session])
    }

    func testAdvisoryKeyPromotesVerifiedEntryButNeverQueuesUnknownAudio() async throws {
        engine.gate(text: "now")
        let active = Task { try await scheduler.resultForPlayback(request: request("now")) }
        await waitUntil { self.engine.synthesizedTexts == ["now"] }
        let session = scheduler.newSession()
        let far = VoicevoxSynthesisScheduler.Request(key: "verified", text: "promoted", styleId: 1, session: session)
        XCTAssertTrue(scheduler.enqueuePrefetch(blockIndex: 6, request: far))
        XCTAssertTrue(scheduler.enqueuePrefetch(blockIndex: 4, request: request("other")))
        XCTAssertFalse(scheduler.promoteExistingPrefetch(key: "unknown", blockIndex: 1, session: session))
        XCTAssertTrue(scheduler.promoteExistingPrefetch(key: far.key, blockIndex: 2, session: session))
        engine.openGate(text: "now")
        _ = try await active.value
        await scheduler.waitUntilDrained()
        XCTAssertEqual(engine.synthesizedTexts, ["now", "promoted", "other"])
    }

    func testLockedNextPageFillFollowsCurrentPrefetchAndCommitsCPUAudioToNextPage() async throws {
        let guardText = "now"
        engine.gate(text: guardText)
        let playing = VoicevoxSynthesisSession(generation: scheduler.newSession().generation, playbackID: UUID())
        let fill = LockedIrodoriPlaybackFill(novelID: "novel", chapterNumber: 1, session: playing, revision: 3)
        let active = Task { try await scheduler.resultForPlayback(request: request(guardText)) }
        await waitUntil { self.engine.synthesizedTexts == [guardText] }
        let style = IrodoriConfiguration.styleID
        let later = "次ページ"
        let cpuKey = VoicevoxDiskCacheStore.key(text: later, styleId: style, voiceIdentifier: nil, irodoriCPU: true)
        let gpuKey = VoicevoxDiskCacheStore.key(text: later, styleId: style)
        let nextPage = VoicevoxSynthesisScheduler.FillDestination(novelID: "novel", chapterNumber: 2, isPermanent: false)
        let queued = VoicevoxSynthesisScheduler.Request(key: cpuKey, text: later, styleId: style, session: playing,
                                                         irodoriCPU: true, lockedIrodoriFill: fill)
        let result = Task { try await scheduler.resultForBackgroundFill(request: queued, destination: nextPage, requiresCommit: true) }
        await waitUntil { self.scheduler.status(key: cpuKey) == .pending }
        XCTAssertTrue(scheduler.enqueuePrefetch(blockIndex: 2, request: request("current-page-tail")))
        engine.openGate(text: guardText)
        _ = try await active.value
        _ = try await result.value
        await scheduler.waitUntilDrained()
        XCTAssertEqual(engine.synthesizedTexts, [guardText, "current-page-tail", later])
        XCTAssertEqual(stores.diskDestination(key: cpuKey), nextPage)
        XCTAssertNil(stores.disk[gpuKey])
        _ = try await scheduler.resultForPlayback(request: queued)
        XCTAssertEqual(engine.synthesizedTexts, [guardText, "current-page-tail", later])
    }

    func testCPUPlaybackDoesNotReuseGPUResultOrReplaceGPUAudio() async throws {
        let style = IrodoriConfiguration.styleID
        let text = "同じ本文"
        let gpuKey = VoicevoxDiskCacheStore.key(text: text, styleId: style)
        let cpuKey = VoicevoxDiskCacheStore.key(text: text, styleId: style, voiceIdentifier: nil, irodoriCPU: true)
        XCTAssertNotEqual(cpuKey, gpuKey)
        let gpuAudio = Data([1])
        stores.putMemory(key: gpuKey, data: gpuAudio)
        let cpuAudio = try await scheduler.resultForPlayback(request: .init(key: cpuKey, text: text, styleId: style, irodoriCPU: true))
        XCTAssertEqual(cpuAudio, Data("wav:同じ本文".utf8))
        await scheduler.waitUntilDrained()
        XCTAssertEqual(stores.memory[gpuKey], gpuAudio)
        XCTAssertEqual(engine.synthesizedTexts, [text])
    }

    func testLateCPUResultCannotSatisfyRestartAtSameText() async throws {
        let text = "同じ位置から再開"
        let style = IrodoriConfiguration.styleID
        let key = VoicevoxDiskCacheStore.key(text: text, styleId: style, voiceIdentifier: nil, irodoriCPU: true)
        engine.gate(text: text)
        let prior = scheduler.newSession()
        let oldTask = Task { try await scheduler.resultForPlayback(request: .init(key: key, text: text, styleId: style, session: prior, irodoriCPU: true)) }
        await waitUntil { self.engine.synthesizedTexts == [text] }
        let stopped = scheduler.suspendRequests()
        // The mock deliberately finishes successfully after the old waiter is rejected.
        engine.openGate(text: text)
        do {
            _ = try await oldTask.value
            XCTFail("A stopped playback session received audio")
        } catch is CancellationError {}
        await scheduler.waitUntilDrained()
        XCTAssertNil(stores.memory[key])
        scheduler.completeSuspension(stopped)
        XCTAssertTrue(scheduler.resumeRequests())
        let fresh = scheduler.newSession()
        XCTAssertNotEqual(prior, fresh)
        let result = try await scheduler.resultForPlayback(request: .init(key: key, text: text, styleId: style, session: fresh, irodoriCPU: true))
        XCTAssertEqual(result, Data("wav:同じ位置から再開".utf8))
        XCTAssertEqual(engine.synthesizedTexts, [text, text])
    }

    // MARK: - 失敗と状態

    /// 合成の失敗は、待っている全員へエラーとして届く。
    func testFailureIsDeliveredToWaiters() async throws {
        struct FakeError: Error {}
        engine.fail(text: "失敗する", with: FakeError())
        do {
            _ = try await scheduler.resultForPlayback(request: request("失敗する"))
            XCTFail("エラーが投げられるべき")
        } catch {
            XCTAssertTrue(error is FakeError)
        }
    }

    /// 誰も待っていない先行合成の失敗は、報告先へ届く(黙って消えない)。
    func testUnobservedFailureIsReported() async throws {
        struct FakeError: Error {}
        engine.fail(text: "静かに失敗する", with: FakeError())
        scheduler.enqueuePrefetch(blockIndex: 1, request: request("静かに失敗する"))
        await waitUntil { self.stores.unobservedErrors.isEmpty == false }
        XCTAssertEqual(stores.unobservedErrors, ["静かに失敗する"])
    }

    /// 再生が待っている間は isPlaybackSynthesisPending が true(固着検出が頼りにする)。
    func testIsPlaybackSynthesisPendingDuringPlaybackRequest() async throws {
        engine.gate(text: "再生が待つ物")
        XCTAssertFalse(scheduler.isPlaybackSynthesisPending)
        async let data = scheduler.resultForPlayback(request: request("再生が待つ物"))
        await waitUntil { self.scheduler.isPlaybackSynthesisPending }
        XCTAssertTrue(scheduler.isPlaybackSynthesisPending)
        engine.openGate(text: "再生が待つ物")
        _ = try await data
        XCTAssertFalse(scheduler.isPlaybackSynthesisPending)
    }

    /// 先行合成の完成品はメモリ層に置かれ、ディスク層にも積まれる。
    func testPrefetchResultIsStoredToMemoryAndDisk() async throws {
        let target = request("普通の先行合成")
        scheduler.enqueuePrefetch(blockIndex: 1, request: target)
        await waitUntil { self.stores.memory[target.key] != nil && self.stores.disk[target.key] != nil }
        XCTAssertEqual(stores.memory[target.key], Data("wav:普通の先行合成".utf8))
        XCTAssertEqual(stores.disk[target.key], Data("wav:普通の先行合成".utf8))
    }
    func testEngineSwitchCancelsQueueAndWaitsForInFlightWork() async throws {
        engine.gate(text: "in-flight")
        let running = Task { try await self.scheduler.resultForPlayback(request: self.request("in-flight")) }
        await waitUntil { self.engine.synthesizedTexts == ["in-flight"] }
        scheduler.enqueuePrefetch(blockIndex: 1, request: request("prefetch"))
        let fill = Task { try await self.scheduler.resultForBackgroundFill(request: self.request("fill"), destination: self.fillDestination()) }
        await waitUntil { self.scheduler.status(key: "1::fill") == .pending }
        let closed = scheduler.suspendRequests()
        XCTAssertFalse(scheduler.resumeRequests())
        XCTAssertFalse(scheduler.enqueuePrefetch(blockIndex: 2, request: request("late")))
        for task in [running, fill] {
            do { _ = try await task.value; XCTFail("切り替えで要求を取り消すこと") }
            catch is CancellationError {} catch { XCTFail("unexpected: \(error)") }
        }
        let drained = expectation(description: "drained after native work")
        let waiting = Task {
            await self.scheduler.waitUntilDrained()
            self.engine.events.append("drained")
            drained.fulfill()
        }
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertFalse(engine.events.events.contains("drained"))
        XCTAssertEqual(engine.synthesizedTexts, ["in-flight"])
        engine.openGate(text: "in-flight")
        await fulfillment(of: [drained], timeout: 2)
        await waiting.value
        scheduler.completeSuspension(closed)
        XCTAssertTrue(scheduler.resumeRequests())
        _ = try await scheduler.resultForPlayback(request: request("new"))
        XCTAssertEqual(engine.synthesizedTexts, ["in-flight", "new"])
    }

    func testOldProducerIsRejectedAfterExplicitResume() async throws {
        let oldSession = scheduler.newSession()
        let closed = scheduler.suspendRequests()
        await scheduler.waitUntilDrained()
        scheduler.completeSuspension(closed)
        XCTAssertTrue(scheduler.resumeRequests())
        var stale = request("old-producer")
        stale.session = oldSession
        XCTAssertFalse(scheduler.enqueuePrefetch(blockIndex: 0, request: stale))
        do {
            _ = try await scheduler.resultForBackgroundFill(request: stale, destination: fillDestination())
            XCTFail("古い生成バッチは再有効化後も取り消す")
        } catch is CancellationError {} catch { XCTFail("unexpected: \(error)") }
        engine.gate(text: "new-producer")
        let fresh = Task { try await self.scheduler.resultForPlayback(request: self.request("new-producer")) }
        await waitUntil { self.engine.synthesizedTexts == ["new-producer"] }
        scheduler.enqueuePrefetch(blockIndex: 1, request: request("fresh-prefetch"))
        scheduler.cancelPendingPrefetch(session: oldSession)
        XCTAssertEqual(scheduler.status(key: "1::fresh-prefetch"), .pending,
                       "古い読み上げの終了処理で新しい先読みを取り消さない")
        engine.openGate(text: "new-producer")
        _ = try await fresh.value
        await waitUntil { self.engine.synthesizedTexts.contains("fresh-prefetch") }
        XCTAssertEqual(engine.synthesizedTexts, ["new-producer", "fresh-prefetch"])
    }

}

// Investigation fixture: documents the existing gap, not a desired scheduler contract.
private actor MixedEngineGapProbe: VoicevoxSynthesisEngine {
    private let ownership = BufferedModelOwnership(automaticallyReleasesVoicevox: false) { _ in }
    private var nativeKeys: [String] = []
    func synthesizeBlock(text: String, styleId: UInt32) async throws -> Data { Data([7]) }
    func synthesizeBlock(request: VoicevoxSynthesisScheduler.Request) async throws -> Data {
        let engine: BufferedModelOwnership.Engine = request.styleId == IrodoriConfiguration.styleID ? .irodori : .voicevox
        return try await ownership.withEngine(engine, allowsSwitch: request.allowsEngineSwitch) {
            await self.record(request.key)
        }
    }
    private func record(_ key: String) -> Data { nativeKeys.append(key); return Data([7]) }
    func keys() -> [String] { nativeKeys }
}

extension VoicevoxSynthesisSchedulerTest {
    func testMixedEngineSpeculationLeavesVoicevoxHoleUntilDemandInvestigation() async throws {
        let engine = MixedEngineGapProbe(), stores = SchedulerFakeStores()
        let queue = VoicevoxSynthesisScheduler(engine: engine, storage: stores.storage)
        func item(_ text: String, _ style: UInt32) -> VoicevoxSynthesisScheduler.Request {
            .init(key: VoicevoxDiskCacheStore.key(text: text, styleId: style, voiceIdentifier: "fixture"),
                  text: text, styleId: style, voiceIdentifier: "fixture")
        }
        let first = item("Synthetic narration first.", IrodoriConfiguration.styleID)
        let hole = item("Synthetic dialogue.", 21)
        let later = item("Synthetic narration later.", IrodoriConfiguration.styleID)
        _ = try await queue.resultForPlayback(request: first)
        await queue.waitUntilDrained()
        XCTAssertTrue(queue.enqueuePrefetch(blockIndex: 36, request: hole))
        XCTAssertTrue(queue.enqueuePrefetch(blockIndex: 37, request: later))
        await queue.waitUntilDrained()
        XCTAssertNil(stores.memory[hole.key], "Other-engine prefetch is rejected before synthesis")
        XCTAssertNil(stores.disk[hole.key])
        XCTAssertNotNil(stores.memory[later.key], "Later current-engine audio can still complete, leaving a hole")
        let before = await engine.keys()
        XCTAssertEqual(before, [first.key, later.key])
        for _ in 0..<2 {
            do {
                _ = try await queue.resultForBackgroundFill(request: hole,
                    destination: .init(novelID: "mixed-gap-fixture", chapterNumber: 1, isPermanent: false))
                XCTFail("Temporary fill unexpectedly switched model ownership")
            } catch is CancellationError {
                XCTAssertFalse(Task.isCancelled, "Policy rejection is not user/task cancellation")
            }
            await queue.waitUntilDrained()
        }
        XCTAssertNil(stores.memory[hole.key]); XCTAssertNotNil(stores.memory[later.key])
        let audio = try await queue.resultForPlayback(request: hole)
        await queue.waitUntilDrained()
        // Demand audio is returned to its caller; only prefetch entries populate scheduler memory.
        XCTAssertEqual(audio, Data([7]), "The same key returns audio once demand may switch engines")
        let after = await engine.keys()
        XCTAssertEqual(after, [first.key, later.key, hole.key])
        print("[MixedGapFixture] prefetch_voicevox=cancelled later_irodori=ready temporary_fill_cancelled=2 task_cancelled=false demand_same_key=returned_audio")
    }
}

private final class FrontierQueueReference: @unchecked Sendable {
    private let lock = NSLock()
    private var value: VoicevoxSynthesisScheduler?
    func set(_ queue: VoicevoxSynthesisScheduler) { lock.lock(); value = queue; lock.unlock() }
    func current(_ request: VoicevoxSynthesisScheduler.Request) -> Bool {
        lock.lock(); let queue = value; lock.unlock()
        return queue?.isCurrentRecoveryRequest(request) == true
    }
}

private actor MixedFrontierProbe: VoicevoxSynthesisEngine {
    let ownership: BufferedModelOwnership
    let stores: SchedulerFakeStores
    let reference: FrontierQueueReference
    let keys: [String?]
    var state = BufferedPlaybackFrontierState(foreground: true, playing: true, currentRequest: true, sessionMatches: true, chapterMatches: true, frontierMatches: true)
    private var generated: [String] = []
    private var active = 0
    private var overlap = false
    init(stores: SchedulerFakeStores, reference: FrontierQueueReference, keys: [String?], unload: @escaping @Sendable (BufferedModelOwnership.Engine) async throws -> Void = { _ in }) {
        self.stores = stores; self.reference = reference; self.keys = keys
        ownership = BufferedModelOwnership(automaticallyReleasesVoicevox: false, unload: unload)
    }
    func synthesizeBlock(text: String, styleId: UInt32) async throws -> Data { Data([7]) }
    func synthesizeBlock(request: VoicevoxSynthesisScheduler.Request) async throws -> Data {
        let target: BufferedModelOwnership.Engine = request.styleId == IrodoriConfiguration.styleID ? .irodori : .voicevox
        return try await ownership.withEngine(target, allowsSwitch: request.allowsEngineSwitch,
            authorizeSpeculation: { await self.eligible(request) }) {
            await self.record(request.text)
        }
    }
    private func eligible(_ request: VoicevoxSynthesisScheduler.Request) -> Bool {
        guard let context = request.playbackContext else { return false }
        var actual = state
        actual.currentRequest = actual.currentRequest && reference.current(request)
        actual.chapterMatches = actual.chapterMatches && context.novelID == "fixture" && context.chapterNumber == 1
        actual.frontierMatches = BufferedPlaybackFrontierState.matchesFrontier(current: 0, target: context.blockIndex, key: request.key,
            keyAt: { self.keys.indices.contains($0) ? self.keys[$0] : nil },
            isAvailable: { self.stores.memory[$0] != nil || self.stores.disk[$0] != nil })
        return actual.permitsHandoff
    }
    private func record(_ key: String) -> Data {
        active += 1; if active > 1 { overlap = true }
        generated.append(key); active -= 1
        return Data([7])
    }
    func results() -> ([String], Bool) { (generated, overlap) }
    func invalidate(_ field: Int) {
        switch field {
        case 0: state.foreground = false
        case 1: state.playing = false
        case 2: state.sessionMatches = false
        case 3: state.chapterMatches = false
        default: state.currentRequest = false
        }
    }
}

final class BufferedPlaybackFrontierTest: XCTestCase {
    private func item(_ key: String, _ style: UInt32, _ index: Int) -> VoicevoxSynthesisScheduler.Request {
        var request = VoicevoxSynthesisScheduler.Request(key: VoicevoxDiskCacheStore.key(text: key, styleId: style), text: key, styleId: style)
        request.playbackContext = .init(novelID: "fixture", chapterNumber: 1, blockIndex: index)
        return request
    }
    func testMixedFrontierCreatesNearVoicevoxBeforeLaterIrodoriAndReusesAudio() async throws {
        let stores = SchedulerFakeStores(), reference = FrontierQueueReference()
        let engine = MixedFrontierProbe(stores: stores, reference: reference, keys: [item("playing", IrodoriConfiguration.styleID, 0).key, item("voicevox", 21, 1).key, item("irodori", IrodoriConfiguration.styleID, 2).key, item("voicevox2", 2, 3).key])
        let queue = VoicevoxSynthesisScheduler(engine: engine, storage: stores.storage); reference.set(queue)
        _ = try await queue.resultForPlayback(request: item("playing", IrodoriConfiguration.styleID, 0))
        let near = item("voicevox", 21, 1), later = item("irodori", IrodoriConfiguration.styleID, 2)
        XCTAssertTrue(queue.enqueuePrefetch(blockIndex: 1, request: near))
        XCTAssertTrue(queue.enqueuePrefetch(blockIndex: 2, request: later))
        await queue.waitUntilDrained()
        XCTAssertNotNil(stores.memory[near.key]); XCTAssertNotNil(stores.memory[later.key])
        let audio = try await queue.resultForPlayback(request: near)
        XCTAssertEqual(audio, Data([7]))
        _ = try await queue.resultForBackgroundFill(request: item("voicevox2", 2, 3), destination: .init(novelID: "fixture", chapterNumber: 1, isPermanent: false))
        await queue.waitUntilDrained()
        let result = await engine.results()
        XCTAssertEqual(result.0, ["playing", "voicevox", "irodori", "voicevox2"])
        XCTAssertFalse(result.1)
        XCTAssertNotNil(stores.disk[item("voicevox2", 2, 3).key])
    }
    func testStoppedBackgroundOldSessionAndChapterDoNotSwitchOrFillLaterHole() async throws {
        for field in 0..<5 {
            let stores = SchedulerFakeStores(), reference = FrontierQueueReference()
            let engine = MixedFrontierProbe(stores: stores, reference: reference, keys: [item("playing", IrodoriConfiguration.styleID, 0).key, item("near", 21, 1).key, item("far", IrodoriConfiguration.styleID, 2).key])
            let queue = VoicevoxSynthesisScheduler(engine: engine, storage: stores.storage); reference.set(queue)
            _ = try await queue.resultForPlayback(request: item("playing", IrodoriConfiguration.styleID, 0))
            await engine.invalidate(field)
            XCTAssertTrue(queue.enqueuePrefetch(blockIndex: 1, request: item("near", 21, 1)))
            XCTAssertTrue(queue.enqueuePrefetch(blockIndex: 2, request: item("far", IrodoriConfiguration.styleID, 2)))
            await queue.waitUntilDrained()
            let result = await engine.results(); XCTAssertEqual(result.0, ["playing"])
            XCTAssertNil(stores.memory[item("near", 21, 1).key]); XCTAssertNil(stores.memory[item("far", IrodoriConfiguration.styleID, 2).key])
        }
    }
    func testFrontierReadinessUsesFullKeySkipsSystemAndCannotLeapOverMissingBlock() {
        let keys: [String?] = ["playing", nil, "full", "later", "full"]
        func match(_ target: Int, _ key: String, _ ready: Set<String>) -> Bool {
            BufferedPlaybackFrontierState.matchesFrontier(current: 0, target: target, key: key, keyAt: { keys[$0] }, isAvailable: { ready.contains($0) })
        }
        XCTAssertTrue(match(2, "full", []))
        XCTAssertFalse(match(3, "later", []))
        XCTAssertFalse(match(3, "later", ["partial-full"]))
        XCTAssertTrue(match(3, "later", ["full"]))
        XCTAssertFalse(match(4, "full", ["full", "later"]))
    }
    func testAllEligibilityConditionsAreRequired() {
        for field in 0..<6 {
            var state = BufferedPlaybackFrontierState(foreground: true, playing: true, currentRequest: true, sessionMatches: true, chapterMatches: true, frontierMatches: true)
            XCTAssertTrue(state.permitsHandoff)
            switch field {
            case 0: state.foreground = false
            case 1: state.playing = false
            case 2: state.currentRequest = false
            case 3: state.sessionMatches = false
            case 4: state.chapterMatches = false
            default: state.frontierMatches = false
            }
            XCTAssertFalse(state.permitsHandoff)
        }
    }
    private actor Gate {
        var entered = false
        var continuation: CheckedContinuation<Void, Never>?
        func wait() async { entered = true; await withCheckedContinuation { continuation = $0 } }
        func open() { continuation?.resume(); continuation = nil }
    }
    private actor Eligibility {
        var valid = true
        var calls = 0
        func check() -> Bool { calls += 1; return valid }
        func invalidate() { valid = false }
    }
    func testStopDuringUnloadRejectsHandoffBeforeNewNativeStarts() async throws {
        let gate = Gate(), eligibility = Eligibility()
        let owner = BufferedModelOwnership { _ in await gate.wait() }
        _ = try await owner.withEngine(.irodori) { 1 }
        let handoff = Task {
            try await owner.withEngine(.voicevox, allowsSwitch: false, authorizeSpeculation: { await eligibility.check() }) {
                XCTFail("Stale handoff must not reach native"); return 2
            }
        }
        while await !gate.entered { await Task.yield() }
        await eligibility.invalidate(); await gate.open()
        do { _ = try await handoff.value; XCTFail("Expected deferred stale handoff") } catch is BufferedSpeculationDeferred {}
        let calls = await eligibility.calls; XCTAssertEqual(calls, 2)
    }
    func testSchedulerGenerationChangeDuringUnloadCannotStartOrPublishStaleAudio() async throws {
        let stores = SchedulerFakeStores(), reference = FrontierQueueReference(), gate = Gate()
        let playing = item("playing", IrodoriConfiguration.styleID, 0), near = item("near", 21, 1)
        let engine = MixedFrontierProbe(stores: stores, reference: reference, keys: [playing.key, near.key], unload: { _ in await gate.wait() })
        let queue = VoicevoxSynthesisScheduler(engine: engine, storage: stores.storage); reference.set(queue)
        _ = try await queue.resultForPlayback(request: playing)
        XCTAssertTrue(queue.enqueuePrefetch(blockIndex: 1, request: near))
        while await !gate.entered { await Task.yield() }
        queue.cancelPendingPrefetch()
        await gate.open(); await queue.waitUntilDrained()
        let result = await engine.results(); XCTAssertEqual(result.0, ["playing"])
        XCTAssertNil(stores.memory[near.key]); XCTAssertNil(stores.disk[near.key])
    }
    func testStateIsValidatedAfterWaitingForAnotherNativeLease() async throws {
        let gate = Gate(), eligibility = Eligibility(), owner = BufferedModelOwnership { _ in }
        let first = Task { try await owner.withEngine(.irodori) { await gate.wait(); return 1 } }
        while await !gate.entered { await Task.yield() }
        let waiting = Task {
            try await owner.withEngine(.voicevox, allowsSwitch: false, authorizeSpeculation: { await eligibility.check() }) {
                XCTFail("Stopped playback cannot switch after lease wait"); return 2
            }
        }
        await eligibility.invalidate(); await gate.open(); _ = try await first.value
        do { _ = try await waiting.value; XCTFail("Expected deferred") } catch is BufferedSpeculationDeferred {}
    }
    func testCancelledLeaseWaitCannotSwitch() async throws {
        let gate = Gate(), owner = BufferedModelOwnership { _ in }
        let first = Task { try await owner.withEngine(.irodori) { await gate.wait(); return 1 } }
        while await !gate.entered { await Task.yield() }
        let waiting = Task {
            try await owner.withEngine(.voicevox, allowsSwitch: false, authorizeSpeculation: { XCTFail("Cancelled before validation"); return true }) {
                XCTFail("Cancelled handoff reached native"); return 2
            }
        }
        waiting.cancel(); await gate.open(); _ = try await first.value
        do { _ = try await waiting.value; XCTFail("Expected cancellation") } catch is CancellationError {}
    }
}

extension BufferedPlaybackFrontierTest {
    private actor DeferredDemandProbe: VoicevoxSynthesisEngine {
        var calls = 0
        var entered = false
        var continuation: CheckedContinuation<Void, Never>?
        let alwaysDefer: Bool
        init(alwaysDefer: Bool = false) { self.alwaysDefer = alwaysDefer }
        func synthesizeBlock(text: String, styleId: UInt32) async throws -> Data {
            calls += 1
            if alwaysDefer { throw BufferedSpeculationDeferred() }
            if calls == 1 {
                entered = true
                await withCheckedContinuation { continuation = $0 }
                throw BufferedSpeculationDeferred()
            }
            return Data([8])
        }
        func open() { continuation?.resume(); continuation = nil }
    }
    func testDemandDeferralRetriesAtMostOnce() async throws {
        let engine = DeferredDemandProbe(alwaysDefer: true), stores = SchedulerFakeStores()
        let queue = VoicevoxSynthesisScheduler(engine: engine, storage: stores.storage)
        do { _ = try await queue.resultForPlayback(request: .init(key: "demand", text: "demand", styleId: 21)); XCTFail("Expected final deferral") }
        catch is BufferedSpeculationDeferred {}
        await queue.waitUntilDrained()
        let calls = await engine.calls; XCTAssertEqual(calls, 2)
    }
    func testOldDemandCannotRetryAfterStopButFreshDemandCanResume() async throws {
        let engine = DeferredDemandProbe(), stores = SchedulerFakeStores()
        let queue = VoicevoxSynthesisScheduler(engine: engine, storage: stores.storage)
        let request = VoicevoxSynthesisScheduler.Request(key: "demand", text: "demand", styleId: 21)
        let old = Task { try await queue.resultForPlayback(request: request) }
        while await !engine.entered { await Task.yield() }
        queue.cancelPendingPrefetch()
        await engine.open()
        do { _ = try await old.value; XCTFail("Stopped demand must not retry") } catch is CancellationError {}
        await queue.waitUntilDrained()
        let before = await engine.calls; XCTAssertEqual(before, 1)
        let audio = try await queue.resultForPlayback(request: request)
        XCTAssertEqual(audio, Data([8]))
        let after = await engine.calls; XCTAssertEqual(after, 2)
    }
}


extension BufferedPlaybackFrontierTest {
    @MainActor func testMixedQueueReadinessDrivesActualReaderOverlay() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let disk = VoicevoxDiskCacheStore(rootDirectory: root), memory = VoicevoxWavCache(entryCapacity: 4, totalByteLimit: 100)
        let stores = SchedulerFakeStores(), reference = FrontierQueueReference(), base = stores.storage
        let playing = item("playing", IrodoriConfiguration.styleID, 0)
        let near = item("voicevox", 21, 1), later = item("irodori", IrodoriConfiguration.styleID, 2)
        let storage = VoicevoxSynthesisScheduler.Storage(peekMemory: base.peekMemory, peekDisk: base.peekDisk, isOnDisk: base.isOnDisk,
            storeToMemory: { request, data in base.storeToMemory(request, data); memory.store(key: request.key, data: data) },
            storeToDisk: { request, data, destination in
                base.storeToDisk(request, data, destination)
                try? disk.store(novelID: "fixture", chapterNumber: 1, key: request.key, data: data, durationSeconds: 1, area: .temporary)
            }, onUnobservedError: base.onUnobservedError)
        let engine = MixedFrontierProbe(stores: stores, reference: reference, keys: [playing.key, near.key, later.key])
        let queue = VoicevoxSynthesisScheduler(engine: engine, storage: storage); reference.set(queue)
        let view = UITextView(); view.text = "ABC"; view.selectedRange = NSRange(location: 1, length: 1)
        let overlay = ReaderAudioColorOverlay(textView: view, availability: { keys, novel, chapter in
            memory.availableKeys(among: keys).union(disk.availableKeys(novelID: novel, chapterNumber: chapter, among: keys))
        })
        let segments = [playing, near, later].enumerated().map { index, request in
            ReaderAudioColorSegment(range: NSRange(location: index, length: 1), speech: request.text,
                engine: request.styleId == IrodoriConfiguration.styleID ? "IRODORI" : "VOICEVOX", voice: "fixture", speakerKey: request.key, key: request.key)
        }
        overlay.configure(text: view.text, novelID: "fixture", chapter: 1, segments: segments); overlay.setEnabled(true)
        for _ in 0..<100 { if overlay.snapshotCount > 0 { break }; try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertNil(view.textStorage.attribute(.backgroundColor, at: 1, effectiveRange: nil))
        _ = try await queue.resultForPlayback(request: playing)
        XCTAssertTrue(queue.enqueuePrefetch(blockIndex: 1, request: near)); XCTAssertTrue(queue.enqueuePrefetch(blockIndex: 2, request: later))
        await queue.waitUntilDrained()
        let count = overlay.snapshotCount; overlay.refresh()
        for _ in 0..<100 { if overlay.snapshotCount > count { break }; try await Task.sleep(nanoseconds: 10_000_000) }
        for index in [1, 2] { XCTAssertNotNil(view.textStorage.attribute(.backgroundColor, at: index, effectiveRange: nil)) }
        XCTAssertEqual(view.selectedRange, NSRange(location: 1, length: 1))
        let generated = await engine.results(); XCTAssertEqual(generated.0, ["playing", "voicevox", "irodori"])
        overlay.setEnabled(false)
        XCTAssertNil(view.textStorage.attribute(.backgroundColor, at: 1, effectiveRange: nil))
    }
}
