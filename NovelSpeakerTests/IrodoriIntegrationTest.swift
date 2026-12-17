import XCTest
import UIKit
@testable import NovelSpeaker

final class IrodoriIntegrationTest: XCTestCase {
    @MainActor func testSettingsTabBadgeClearsWithoutWaitingForAnnouncements() async {
        let settings = SettingsViewController()
        let navigation = UINavigationController(rootViewController: settings)
        navigation.tabBarItem.badgeValue = "!"
        var localUnread = false
        var deliver: ((Bool) -> Void)?
        settings.updateTabBadge(hasUnreadLog: { localUnread }, checkImportant: { deliver = $0 })
        XCTAssertNil(navigation.tabBarItem.badgeValue)

        // An independent announcement must keep the shared tab badge alive.
        deliver?(true)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertEqual(navigation.tabBarItem.badgeValue, "!")

        // A delayed "no announcements" reply cannot clear a newer local error.
        localUnread = true
        deliver?(false)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertEqual(navigation.tabBarItem.badgeValue, "!")
    }

    #if !targetEnvironment(macCatalyst)
    func testSE2UsesCPUInBothStatesAndDoesNotChangeOtherPlaybackRoutes() {
        XCTAssertTrue(IrodoriRuntime.routesPlaybackToCPU(foreground: true, supportsBackgroundCPU: false, isSE2Probe: true))
        XCTAssertTrue(IrodoriRuntime.routesPlaybackToCPU(foreground: false, supportsBackgroundCPU: false, isSE2Probe: true))
        XCTAssertFalse(IrodoriRuntime.routesPlaybackToCPU(foreground: true, supportsBackgroundCPU: true, isSE2Probe: false))
        XCTAssertTrue(IrodoriRuntime.routesPlaybackToCPU(foreground: false, supportsBackgroundCPU: true, isSE2Probe: false))
        XCTAssertFalse(IrodoriRuntime.routesPlaybackToCPU(foreground: false, supportsBackgroundCPU: false, isSE2Probe: false))
    }

    func testProductDeviceRoutingIncludesA13AndAllEligibleGPUDevices() {
        for device in ["iPhone12,1", "iPhone12,3", "iPhone12,5", "iPhone12,8", "iPad12,1", "iPad12,2"] {
            XCTAssertEqual(IrodoriRuntime.productPlaybackMode(device: device, iosMajor: 18, gpuFamily7: false), .cpuOnly)
        }
        for device in ["iPhone13,2", "iPhone13,4", "iPhone18,2", "iPad13,1"] {
            XCTAssertEqual(IrodoriRuntime.productPlaybackMode(device: device, iosMajor: 18, gpuFamily7: true), .gpuWithBackgroundCPU)
        }
        XCTAssertEqual(IrodoriRuntime.productPlaybackMode(device: "iPhone8,2", iosMajor: 18, gpuFamily7: false), .unsupported)
        XCTAssertEqual(IrodoriRuntime.productPlaybackMode(device: "iPhone13,4", iosMajor: 17, gpuFamily7: true), .unsupported)
        XCTAssertEqual(IrodoriRuntime.productPlaybackMode(device: "", iosMajor: 27, gpuFamily7: true), .unsupported)
    }

    func testSE2ProbeCatalogKeepsMFForPlaybackAndQ4KForVoiceDesign() throws {
        let catalog = IrodoriModelCatalog.embedded
        let context = IrodoriModelCatalog.Context(runtime: catalog.requirements.runtime,
            commit: catalog.requirements.speechCommit, iosMajor: 18, gpuFamily: 0, isMFCPUProbe: true)
        XCTAssertNoThrow(try catalog.validate(context: context))
        XCTAssertEqual(catalog.models.filter { context.canSelectForPlayback($0) }.map(\.sha256),
                       [IrodoriRuntime.pdd4CPUModelSHA256, IrodoriRuntime.pdd2CPUModelSHA256, IrodoriRuntime.mfCPUModelSHA256])
        XCTAssertEqual(catalog.models.filter { context.isVoiceDesignOnly($0) && context.canUse($0) }.map(\.sha256),
                       [IrodoriRuntime.captionCPUModelSHA256])
    }

    func testPDDModelChoicesKeepLegacyMFUsableWithoutOfferingIt() throws {
        let catalog = IrodoriModelCatalog.embedded
        let a13 = IrodoriModelCatalog.Context(runtime: catalog.requirements.runtime,
            commit: catalog.requirements.speechCommit, iosMajor: 18, gpuFamily: 0, isMFCPUProbe: true)
        let gpu = IrodoriModelCatalog.Context(runtime: catalog.requirements.runtime,
            commit: catalog.requirements.speechCommit, iosMajor: 18, gpuFamily: 7, isMFCPUProbe: false)
        let pdd = ["irodori-small-pdd4-v5-q8_0", "irodori-small-pdd2-v5-q8_0"]
        XCTAssertEqual(catalog.models.filter { a13.canOfferNewDownload($0) }.map(\.id), pdd)
        XCTAssertEqual(catalog.models.filter { gpu.canOfferNewDownload($0) }.map(\.id), pdd + ["irodori-small-v5-q4_k"])
        let mf = try XCTUnwrap(catalog.models.first { $0.sha256 == IrodoriRuntime.mfCPUModelSHA256 })
        XCTAssertFalse(mf.isListedForNewDownload)
        XCTAssertTrue(a13.canSelectForPlayback(mf))
        XCTAssertTrue(gpu.canSelectForPlayback(mf))
        XCTAssertEqual(catalog.models.filter { $0.pddSteps != nil }.map(\.expectedLayout), [6, 6])
        XCTAssertNoThrow(try IrodoriRuntime.validateSE2CaptionParameters(.init(caption: "明るい声", steps: 2), pddSteps: 2))
        XCTAssertThrowsError(try IrodoriRuntime.validateSE2CaptionParameters(.init(caption: "明るい声", steps: 4), pddSteps: 2))
    }

    func testPDDRealCPUVoiceDesignRegisterAndReadWithEitherModel() throws {
        let root = URL(fileURLWithPath: "/tmp/koto-pdd-port/native-fixtures")
        let pdd4 = root.appendingPathComponent("pdd4.gguf")
        let pdd2 = root.appendingPathComponent("pdd2.gguf")
        guard FileManager.default.isReadableFile(atPath: pdd4.path),
              FileManager.default.isReadableFile(atPath: pdd2.path) else { throw XCTSkip("Local PDD Q8_0 fixtures required") }
        let caps = try IrodoriVoiceCapabilities.inspect(model: pdd4)
        XCTAssertTrue(caps.caption && caps.withoutReference)
        XCTAssertEqual(caps.fixedSteps, 4)
        XCTAssertFalse(caps.steps)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: tmp) }
        func render(_ engine: OpaquePointer?, _ plan: OpaquePointer?) throws -> [Float] {
            var samples: UnsafeMutablePointer<Float>?
            var count = 0
            defer { nsirodori_cpu_free_pcm(samples) }
            XCTAssertEqual(nsirodori_cpu_render(engine, plan, nil, nil, &samples, &count), NSIrodoriCPUOK)
            let data = Array(UnsafeBufferPointer(start: try XCTUnwrap(samples), count: count))
            XCTAssertGreaterThan(count, 0)
            XCTAssertTrue(data.contains { abs($0) > 0.001 })
            return data
        }
        let audio: [Float] = try {
            var engine: OpaquePointer?
            var plan: OpaquePointer?
            defer { nsirodori_cpu_discard(plan); nsirodori_cpu_close(engine) }
            XCTAssertEqual(nsirodori_cpu_open(pdd4.path, &engine), NSIrodoriCPUOK)
            XCTAssertEqual(nsirodori_cpu_prepare_caption(engine, "明るく落ち着いた声", "窓の外に海が見えました。", 42, 0, nil, nil, &plan), NSIrodoriCPUOK)
            return try render(engine, plan)
        }()
        let reference = tmp.appendingPathComponent("reference.wav")
        let voice = tmp.appendingPathComponent("voice.gguf")
        try IrodoriRuntime.referenceWav(audio, rate: 48_000).write(to: reference)
        XCTAssertEqual(nsirodori_cpu_make_voice(pdd4.path, reference.path, voice.path, nil, nil), NSIrodoriCPUOK)
        let voiceMetadata = try IrodoriVoiceCompatibility(metadata: IrodoriGGUF.read(voice, voice: true))
        for model in [pdd4, pdd2] {
            XCTAssertTrue(voiceMetadata.accepts(model: try IrodoriGGUF.read(model), runtime: IrodoriVoiceAssetStore.runtimeVersion))
            var engine: OpaquePointer?
            var plan: OpaquePointer?
            defer { nsirodori_cpu_discard(plan); nsirodori_cpu_close(engine) }
            XCTAssertEqual(nsirodori_cpu_open(model.path, &engine), NSIrodoriCPUOK)
            XCTAssertEqual(nsirodori_cpu_prepare(engine, voice.path, nil, "けさの電車は時間通りに来ました。", "", 42, 0, nil, nil, &plan, nil), NSIrodoriCPUInvalidInput)
            var frames: Int32 = 0
            XCTAssertEqual(nsirodori_cpu_prepare(engine, voice.path, nil, "けさの電車は時間通りに来ました。", "", 42, 0, nil, nil, &plan, &frames), NSIrodoriCPUOK)
            _ = try render(engine, plan)
        }
    }

    func testSE2CaptionProbeDoesNotAcceptUnsupportedGenerationOptions() throws {
        var params = IrodoriVoiceGenerationParameters(caption: "落ち着いた話し方の成人", text: "窓から朝の光が入ります。", seed: 42, steps: 10)
        XCTAssertNoThrow(try IrodoriRuntime.validateSE2CaptionParameters(params))
        params.steps = 7
        XCTAssertThrowsError(try IrodoriRuntime.validateSE2CaptionParameters(params))
        params.steps = 10
        params.speed = 1
        XCTAssertThrowsError(try IrodoriRuntime.validateSE2CaptionParameters(params))
        params.speed = nil
        params.captionWeight = 3
        XCTAssertThrowsError(try IrodoriRuntime.validateSE2CaptionParameters(params))
        params.captionWeight = nil
        params.caption = " "
        XCTAssertThrowsError(try IrodoriRuntime.validateSE2CaptionParameters(params))
    }

    func testIncrementalIrodoriAdmissionDoesNotReserveTheWholeUtterance() {
        let headroom = IrodoriPlaybackCPUAdmission.checkpointHeadroom
        // Observed on 17 Pro Max: 41.47 seconds used; old estimate 9.824 seconds.
        XCTAssertFalse(IrodoriPlaybackCPUAdmission.permits(used: 41.47, reserving: 9.824))
        XCTAssertTrue(IrodoriPlaybackCPUAdmission.permits(used: 41.47, reserving: headroom))
        XCTAssertTrue(IrodoriPlaybackCPUAdmission.permits(used: 43, reserving: headroom))
        XCTAssertFalse(IrodoriPlaybackCPUAdmission.permits(used: 43.01, reserving: headroom))
        // A model load does not have native checkpoints and still needs its reserve.
        XCTAssertFalse(IrodoriPlaybackCPUAdmission.permits(used: 41.47, reserving: 5))
    }
    #endif

    #if !os(watchOS)
    func testLockedIrodoriFillCountsReadyFuturePagesButDropsPlayedBlocks() {
        var lead = VoicevoxCacheGenerator.LockedFillLead()
        lead.add(10, block: 3, onCurrentPage: true)
        lead.add(15, block: 4, onCurrentPage: true)
        lead.add(20, block: 0, onCurrentPage: false)
        lead.add(14, block: 1, onCurrentPage: false)
        XCTAssertEqual(lead.seconds, 59)
        XCTAssertTrue(VoicevoxCacheLead.shouldKeepGenerating(contiguousLeadSeconds: lead.seconds, thresholdSeconds: 60))
        lead.add(13, block: 2, onCurrentPage: false)
        XCTAssertFalse(VoicevoxCacheLead.shouldKeepGenerating(contiguousLeadSeconds: lead.seconds, thresholdSeconds: 60))
        lead.dropThrough(4)
        XCTAssertEqual(lead.seconds, 47)
    }
    #endif

    func testLockedIrodoriFillDisallowsSeekPageChangeUnlockAndCancellation() {
        let playing = VoicevoxSynthesisSession(generation: 7, playbackID: UUID())
        let restarted = VoicevoxSynthesisSession(generation: 7, playbackID: UUID())
        let fill = LockedIrodoriPlaybackFill(novelID: "fixture", chapterNumber: 10, session: playing, revision: 3)
        XCTAssertTrue(fill.matches(session: playing, chapterNumber: 10, revision: 3, usesCPU: true))
        XCTAssertFalse(fill.matches(session: restarted, chapterNumber: 10, revision: 3, usesCPU: true))
        XCTAssertFalse(fill.matches(session: playing, chapterNumber: 11, revision: 3, usesCPU: true))
        XCTAssertFalse(fill.matches(session: playing, chapterNumber: 10, revision: 4, usesCPU: true))
        XCTAssertFalse(fill.matches(session: playing, chapterNumber: 10, revision: 3, usesCPU: false))
        fill.cancel()
        XCTAssertFalse(fill.matches(session: playing, chapterNumber: 10, revision: 3, usesCPU: true))
    }

    func testForegroundAutomaticFillCanReachThePlaybackFrontierWithAPlaybackID() {
        // The scheduler generation is shared, but only actual playback has a
        // playback ID. The current-chapter fill must use that exact session.
        let fresh = VoicevoxSynthesisSession(generation: 7)
        let playing = VoicevoxSynthesisSession(generation: 7, playbackID: UUID())
        let generated = VoicevoxCacheGenerator.sessionForGeneration(mode: .followingPlayback,
            playbackSession: playing, freshSession: fresh)
        var eligibility = BufferedPlaybackFrontierState(foreground: true, playing: true, currentRequest: true,
            sessionMatches: generated == playing, chapterMatches: true,
            frontierMatches: BufferedPlaybackFrontierState.matchesFrontier(current: 0, target: 1,
                key: "last-block", keyAt: { _ in "last-block" }, isAvailable: { _ in false }))
        XCTAssertTrue(eligibility.permitsHandoff, "作り足しを止めず、再生中のページの末尾を合成できる")
        let afterSeek = VoicevoxSynthesisSession(generation: 7, playbackID: UUID())
        eligibility.sessionMatches = generated == afterSeek
        XCTAssertFalse(eligibility.permitsHandoff, "同じ世代でも、シーク後の別再生には引き継がない")
        XCTAssertEqual(VoicevoxCacheGenerator.sessionForGeneration(mode: .manual,
            playbackSession: playing, freshSession: fresh), fresh)
    }

    func testForegroundFillUsesLivePositionInsteadOfAnOlderBookmark() {
        let saved = VoicevoxCacheGenerator.StartPosition(chapterNumber: 10, blockIndex: 247)
        let live = VoicevoxCacheGenerator.StartPosition(chapterNumber: 10, blockIndex: 255)
        XCTAssertEqual(VoicevoxCacheGenerator.fillStartPosition(saved: saved, live: live), live,
            "古いしおりではなく現在の再生位置から作り足す")
        XCTAssertEqual(VoicevoxCacheGenerator.fillStartPosition(saved: saved, live: nil), saved,
            "手動生成は保存済みのしおりを使う")
    }

    func testForegroundFillSkipsReachedTargetsWithoutSkippingTheNextChapter() {
        let live = VoicevoxCacheGenerator.StartPosition(chapterNumber: 10, blockIndex: 255)
        let targets = [(10, 247), (10, 255), (10, 256), (11, 0)]
        let queued = targets.filter { !VoicevoxCacheGenerator.fillTargetAlreadyReached(chapter: $0.0, block: $0.1, live: live) }
        XCTAssertEqual(queued.map { "\($0.0):\($0.1)" }, ["10:256", "11:0"],
            "再生が追い越した分で作り足し全体を止めない")
        let afterTurn = VoicevoxCacheGenerator.StartPosition(chapterNumber: 11, blockIndex: 0)
        XCTAssertTrue(VoicevoxCacheGenerator.fillTargetAlreadyReached(chapter: 10, block: 256, live: afterTurn))
        XCTAssertFalse(VoicevoxCacheGenerator.fillTargetAlreadyReached(chapter: 10, block: 247, live: nil))
    }

    func testForegroundCPUHandoffRemainsAvailableThroughContinuousPlayback() {
        let handoff = IrodoriForegroundAudioHandoff()
        let playing = VoicevoxSynthesisSession(generation: 7, playbackID: UUID())
        let restarted = VoicevoxSynthesisSession(generation: 7, playbackID: UUID())
        let otherWork = VoicevoxSynthesisSession(generation: 7)
        XCTAssertFalse(handoff.allowsReuse(session: playing, revision: 2))
        handoff.noteBackgroundAudio(session: playing, revision: 3)
        handoff.noteBackgroundAudio(session: otherWork, revision: 3)
        XCTAssertFalse(handoff.allowsReuse(session: restarted, revision: 4))
        XCTAssertFalse(handoff.allowsReuse(session: otherWork, revision: 4))
        XCTAssertFalse(handoff.allowsReuse(session: playing, revision: 5))
        XCTAssertTrue(handoff.allowsReuse(session: playing, revision: 4))
        XCTAssertTrue(handoff.allowsReuse(session: playing, revision: 4), "2ブロック目以降も、GPU版がなければCPU版でつなげる")
        XCTAssertFalse(handoff.allowsReuse(session: restarted, revision: 4))
        XCTAssertFalse(handoff.allowsReuse(session: playing, revision: 6))
        handoff.noteBackgroundAudio(session: playing, revision: 5)
        XCTAssertTrue(handoff.allowsReuse(session: playing, revision: 6))
    }

    func testInterruptionStopsWithoutCompletionOrAdvancingUnreadPosition() {
        final class Observer: SpeakRangeDelegate {
            var interruptions = 0
            var completions = 0
            func willSpeakRange(range: NSRange) {}
            func finishSpeak(isCancel: Bool, speechString: String) { completions += 1 }
            func interruptSpeak(reason: String) { interruptions += 1 }
        }
        let observer = Observer()
        let blocks = SpeechBlockSpeaker()
        blocks.delegate = observer
        blocks.speechBlockArray = ["unread first block text", "unread next block"].map {
            CombinedSpeechBlock(block: SpeechBlockInfo(speechText: $0, displayText: $0, voiceIdentifier: nil, locale: "ja-JP", pitch: 1, rate: 1, volume: 1, delay: 0, isMod: false, type: "IRODORI"))
        }
        blocks.currentSpeakingLocation = 17
        blocks.m_IsSpeaking = true
        let voices = MultiVoiceSpeaker()
        voices.delegate = blocks
        voices.interruptSpeak(reason: "保存音声不足")
        XCTAssertFalse(blocks.m_IsSpeaking)
        XCTAssertEqual(blocks.currentLocation, 17)
        XCTAssertEqual(blocks.currentBlockIndex, 0)
        XCTAssertEqual(observer.interruptions, 1)
        // Stop() の遅れて届くキャンセル完了でも、読み終わりを通知しない。
        blocks.finishSpeak(isCancel: true, speechString: "未読")
        XCTAssertEqual(observer.completions, 0)
        XCTAssertEqual(blocks.currentLocation, 17)
        voices.interruptSpeak(reason: "重複通知")
        XCTAssertEqual(observer.interruptions, 1)
    }

    func testGapMeasurementSeparatesIntentionalDelayAndShortWaits() {
        let reporter = VoicevoxSilenceReporter.shared
        reporter.resetForTesting()
        defer { reporter.resetForTesting() }
        let start = Date(timeIntervalSince1970: 100)
        reporter.notePlaybackEnded(intentionalDelay: 1, at: start)
        XCTAssertEqual(reporter.estimatedExcessGap(at: start.addingTimeInterval(1.3))!, 0.3, accuracy: 0.001)
        XCTAssertNil(reporter.notePlaybackStarting(at: start.addingTimeInterval(1.3)))
        XCTAssertNil(reporter.estimatedExcessGap(at: start.addingTimeInterval(2)))
        reporter.notePlaybackEnded(intentionalDelay: 1, at: start)
        reporter.notePlaybackInterrupted()
        XCTAssertNil(reporter.estimatedExcessGap(at: start.addingTimeInterval(10)))
    }

    func testConfigurationChangesInvalidateAudioButFallbackDoesNot() {
        let defaults = UserDefaults.standard
        let original = defaults.object(forKey: "IrodoriConfiguration")
        defer { if let original { defaults.set(original, forKey: "IrodoriConfiguration") } else { defaults.removeObject(forKey: "IrodoriConfiguration") } }
        var config = IrodoriConfiguration(model: "test.gguf", reference: "speaker.voice.gguf", instructions: "穏やかに")
        config.save()
        let key = VoicevoxDiskCacheStore.key(text: "こんにちは。", styleId: IrodoriConfiguration.styleID)
        XCTAssertNotEqual(key, VoicevoxDiskCacheStore.key(text: "こんにちは。", styleId: 0))
        config.fallback = true; config.save()
        XCTAssertEqual(key, VoicevoxDiskCacheStore.key(text: "こんにちは。", styleId: IrodoriConfiguration.styleID))
        config.reference = "other.voice.gguf"; config.save()
        XCTAssertNotEqual(key, VoicevoxDiskCacheStore.key(text: "こんにちは。", styleId: IrodoriConfiguration.styleID))
    }

    func testIrodoriBlocksCountTowardContinuousBufferedAudio() {
        func block(_ text: String) -> CombinedSpeechBlock {
            CombinedSpeechBlock(block: SpeechBlockInfo(speechText: text, displayText: text, voiceIdentifier: "old-system-voice", locale: "ja-JP", pitch: 1, rate: 1, volume: 1, delay: 0, isMod: false, type: "IRODORI"))
        }
        let seconds = SpeechBlockSpeaker.contiguousPrefetchedLeadSeconds(blocks: [block("A"), block("B"), block("C")], fromIndex: 0) { text, style in
            XCTAssertEqual(style, IrodoriConfiguration.styleID)
            if text == "B" { return nil }
            return Int(3 * VoicevoxAudioFormat.sampleRate * VoicevoxAudioFormat.bytesPerFrame) + VoicevoxAudioFormat.wavHeaderByteCount
        }
        XCTAssertEqual(seconds, 3, accuracy: 0.01)
    }

    func testGeneratedAudioMatchesExistingCacheDurationFormat() throws {
        let pcm = (0..<48000).map { Float(sin(Double($0) * 2 * .pi * 440 / 48000) * 0.1) }
        let wav = try IrodoriRuntime.wav(pcm, rate: 48000)
        XCTAssertEqual(String(data: wav.prefix(4), encoding: .utf8), "RIFF")
        XCTAssertEqual(String(data: wav.subdata(in: 36..<40), encoding: .utf8), "data")
        XCTAssertEqual(Double(wav.count - 44) / 48000, 1, accuracy: 0.01)
        XCTAssertEqual(wav[20], 1) // PCM
        XCTAssertEqual(wav[22], 1) // mono
        XCTAssertEqual(wav[34], 16) // PCM16
    }
}

final class BufferedModelOwnershipTest: XCTestCase {
    private actor Native {
        var loaded: BufferedModelOwnership.Engine?
        var loads = 0
        var unloads = 0
        var overlap = false
        var active = 0
        var events: [String] = []
        func run(_ engine: BufferedModelOwnership.Engine, delay: UInt64 = 0, fail: Bool = false) async throws -> Int {
            if active > 0 { overlap = true }
            active += 1
            defer { active -= 1 }
            if let loaded, loaded != engine { overlap = true }
            if loaded == nil { loaded = engine; loads += 1 }
            events.append("begin-\(engine)")
            if delay > 0 { try await Task.sleep(nanoseconds: delay) }
            if fail { throw NSError(domain: "fake-load", code: 1) }
            events.append("end-\(engine)")
            return loads
        }
        func unload(_ engine: BufferedModelOwnership.Engine) {
            if loaded == engine { loaded = nil; unloads += 1 }
            events.append("unload-\(engine)")
        }
        func state() -> (Int, Int, Bool, [String]) { (loads, unloads, overlap, events) }
    }
    func testBackgroundCancelThenForegroundSpeculativeWorkRecoversWithoutDemand() async throws {
        let native = Native()
        let owner = BufferedModelOwnership { await native.unload($0) }
        do {
            _ = try await owner.withEngine(.irodori) {
                _ = try await native.run(.irodori)
                throw CancellationError() // background interrupted the native operation
            } as Int
            XCTFail("Expected background cancellation")
        } catch is CancellationError {}
        // Same foreground playback is still active; no demand request has arrived.
        _ = try await owner.withEngine(.irodori, allowsSwitch: false, recoverUnowned: { true }) { try await native.run(.irodori) }
        _ = try await owner.withEngine(.irodori, allowsSwitch: false) { try await native.run(.irodori) }
        let state = await native.state()
        XCTAssertEqual(state.0, 2); XCTAssertEqual(state.1, 1); XCTAssertFalse(state.2)
    }
    actor RecoveryGate {
        var waiting = false
        var continuation: CheckedContinuation<Bool, Never>?
        func check() async -> Bool {
            waiting = true
            return await withCheckedContinuation { continuation = $0 }
        }
        func resolve(_ allowed: Bool) { continuation?.resume(returning: allowed); continuation = nil }
    }
    func testSchedulerPrefetchAndTemporaryFillRecoverWithoutDemand() async throws {
        final class Engine: VoicevoxSynthesisEngine, @unchecked Sendable {
            let native: Native
            let owner: BufferedModelOwnership
            var scheduler: VoicevoxSynthesisScheduler!
            init(_ native: Native, _ owner: BufferedModelOwnership) { self.native = native; self.owner = owner }
            func synthesizeBlock(text: String, styleId: UInt32) async throws -> Data { throw CancellationError() }
            func synthesizeBlock(request: VoicevoxSynthesisScheduler.Request) async throws -> Data {
                XCTAssertFalse(request.allowsEngineSwitch, "Neither prefetch nor temporary fill may evict an engine")
                return try await owner.withEngine(.irodori, allowsSwitch: request.allowsEngineSwitch, recoverUnowned: { [self] in
                    scheduler.isCurrentRecoveryRequest(request)
                }) {
                    _ = try await self.native.run(.irodori, delay: 10_000_000)
                    return Data([1, 2, 3])
                }
            }
        }
        for prefetch in [true, false] {
            let native = Native(), owner = BufferedModelOwnership { await native.unload($0) }
            do { _ = try await owner.withEngine(.irodori) { _ = try await native.run(.irodori); throw CancellationError() } as Int } catch is CancellationError {}
            let engine = Engine(native, owner)
            let storage = VoicevoxSynthesisScheduler.Storage(peekMemory: { _ in nil }, peekDisk: { _, _ in nil }, isOnDisk: { _, _ in false }, storeToMemory: { _, _ in }, storeToDisk: { _, _, _ in }, onUnobservedError: { _, _ in })
            let scheduler = VoicevoxSynthesisScheduler(engine: engine, storage: storage)
            engine.scheduler = scheduler
            let text = "synthetic recovery fixture"
            let request = VoicevoxSynthesisScheduler.Request(key: VoicevoxDiskCacheStore.key(text: text, styleId: IrodoriConfiguration.styleID), text: text, styleId: IrodoriConfiguration.styleID, session: scheduler.newSession())
            if prefetch { XCTAssertTrue(scheduler.enqueuePrefetch(blockIndex: 1, request: request)) }
            let result = try await scheduler.resultForBackgroundFill(request: request, destination: .init(novelID: "fixture", chapterNumber: 1, isPermanent: false))
            XCTAssertEqual(result, Data([1, 2, 3]))
            let state = await native.state(); XCTAssertEqual(state.0, 2); XCTAssertEqual(state.1, 1); XCTAssertFalse(state.2)
        }
    }
    func testUnownedRecoveryRejectsEveryIneligiblePlaybackState() async throws {
        let valid = IrodoriPlaybackRecoveryState(foreground: true, playing: true, currentIrodori: true, currentRequest: true, playbackSessionMatches: true)
        for field in 0..<5 {
            var state = valid
            switch field {
            case 0: state.foreground = false
            case 1: state.playing = false
            case 2: state.currentIrodori = false
            case 3: state.currentRequest = false
            default: state.playbackSessionMatches = false
            }
            let captured = state, native = Native()
            let owner = BufferedModelOwnership { await native.unload($0) }
            do {
                _ = try await owner.withEngine(.irodori, allowsSwitch: false, recoverUnowned: { captured.permitsRecovery }) { try await native.run(.irodori) }
                XCTFail("Ineligible state \(field) must not acquire")
            } catch is CancellationError {}
            let result = await native.state(); XCTAssertEqual(result.0, 0)
        }
    }
    func testUnownedRecoveryNeverStealsOtherEngineAndSerializesRequests() async throws {
        let native = Native(), owner = BufferedModelOwnership { await native.unload($0) }
        _ = try await owner.withEngine(.voicevox) { try await native.run(.voicevox) }
        do {
            _ = try await owner.withEngine(.irodori, allowsSwitch: false, recoverUnowned: { XCTFail("Must not ask to recover another engine"); return true }) { try await native.run(.irodori) }
            XCTFail("Must retain VOICEVOX")
        } catch is CancellationError {}
        let state = await native.state(); XCTAssertEqual(state.0, 1); XCTAssertEqual(state.1, 0)
        let empty = BufferedModelOwnership { await native.unload($0) }
        // Release the fake previous model before testing a fresh independent owner.
        await native.unload(.voicevox)
        async let first = empty.withEngine(.irodori, allowsSwitch: false, recoverUnowned: { true }) { try await native.run(.irodori, delay: 20_000_000) }
        async let second = empty.withEngine(.irodori, allowsSwitch: false, recoverUnowned: { true }) { try await native.run(.irodori, delay: 20_000_000) }
        _ = try await (first, second)
        let after = await native.state(); XCTAssertEqual(after.0, 2); XCTAssertFalse(after.2)
    }
    func testRecoveryQueuedBehindOtherEngineCannotStealLease() async throws {
        let native = Native(), owner = BufferedModelOwnership { await native.unload($0) }
        let first = Task { try await owner.withEngine(.voicevox) { try await native.run(.voicevox, delay: 40_000_000) } }
        while await native.state().0 == 0 { await Task.yield() }
        let queued = Task {
            try await owner.withEngine(.irodori, allowsSwitch: false, recoverUnowned: { XCTFail("Other engine owns the lease after waiting"); return true }) { try await native.run(.irodori) }
        }
        _ = try await first.value
        do { _ = try await queued.value; XCTFail("Must not steal ownership after waiting") } catch is CancellationError {}
        let state = await native.state(); XCTAssertEqual(state.0, 1); XCTAssertEqual(state.1, 0); XCTAssertFalse(state.2)
    }
    func testRecoveryRechecksAfterLeaseWaitAndRejectsCancelledTask() async throws {
        let native = Native(), gate = RecoveryGate()
        let owner = BufferedModelOwnership { await native.unload($0) }
        let recovery = Task { try await owner.withEngine(.irodori, allowsSwitch: false, recoverUnowned: { await gate.check() }) { try await native.run(.irodori) } }
        while await !gate.waiting { await Task.yield() }
        let other = Task { try await owner.withEngine(.voicevox) { try await native.run(.voicevox) } }
        // Stop/background/session change is observed by the eligibility callback while holding lease.
        await gate.resolve(false)
        do { _ = try await recovery.value; XCTFail() } catch is CancellationError {}
        _ = try await other.value
        let state = await native.state(); XCTAssertEqual(state.0, 1); XCTAssertFalse(state.2)
        let cancelledNative = Native(), cancelledGate = RecoveryGate()
        let empty = BufferedModelOwnership { await cancelledNative.unload($0) }
        let cancelled = Task { try await empty.withEngine(.irodori, allowsSwitch: false, recoverUnowned: { await cancelledGate.check() }) { try await cancelledNative.run(.irodori) } }
        while await !cancelledGate.waiting { await Task.yield() }
        cancelled.cancel(); await cancelledGate.resolve(true)
        do { _ = try await cancelled.value; XCTFail() } catch is CancellationError {}
        let stopped = await cancelledNative.state(); XCTAssertEqual(stopped.0, 0)
    }
    func testRecoveryRequestRejectsOldSchedulerGenerationAndSession() {
        struct Engine: VoicevoxSynthesisEngine {
            func synthesizeBlock(text: String, styleId: UInt32) async throws -> Data { Data() }
        }
        let storage = VoicevoxSynthesisScheduler.Storage(peekMemory: { _ in nil }, peekDisk: { _, _ in nil }, isOnDisk: { _, _ in false }, storeToMemory: { _, _ in }, storeToDisk: { _, _, _ in }, onUnobservedError: { _, _ in })
        let scheduler = VoicevoxSynthesisScheduler(engine: Engine(), storage: storage)
        var request = VoicevoxSynthesisScheduler.Request(key: "synthetic", text: "fixture", styleId: IrodoriConfiguration.styleID, session: scheduler.newSession(), allowsEngineSwitch: false, schedulingGeneration: 0)
        XCTAssertTrue(scheduler.isCurrentRecoveryRequest(request))
        scheduler.cancelPendingPrefetch()
        XCTAssertFalse(scheduler.isCurrentRecoveryRequest(request))
        request.schedulingGeneration = 1; XCTAssertTrue(scheduler.isCurrentRecoveryRequest(request))
        _ = scheduler.suspendRequests(); XCTAssertFalse(scheduler.isCurrentRecoveryRequest(request))
    }
    func testRepeatedSpeculativeRejectionsDoNotPreventDemandRecovery() async throws {
        let native = Native()
        let owner = BufferedModelOwnership { await native.unload($0) }
        for _ in 0..<260 {
            do {
                _ = try await owner.withEngine(.irodori, allowsSwitch: false) { try await native.run(.irodori) }
                XCTFail("Speculative work must not load an unowned model")
            } catch is CancellationError {} catch { XCTFail("Unexpected error: \(error)") }
        }
        let before = await native.state()
        XCTAssertEqual(before.0, 0)
        _ = try await owner.withEngine(.irodori) { try await native.run(.irodori) }
        _ = try await owner.withEngine(.irodori, allowsSwitch: false) { try await native.run(.irodori) }
        let after = await native.state()
        XCTAssertEqual(after.0, 1)
        XCTAssertFalse(after.2)
    }
    func testAlternatingEnginesNeverOverlapAndSameEngineKeepsModel() async throws {
        let native = Native()
        let owner = BufferedModelOwnership { await native.unload($0) }
        for engine: BufferedModelOwnership.Engine in [.voicevox, .voicevox, .irodori, .irodori, .voicevox, .irodori] {
            _ = try await owner.withEngine(engine) { try await native.run(engine) }
        }
        let state = await native.state()
        XCTAssertEqual(state.0, 4); XCTAssertEqual(state.1, 3); XCTAssertFalse(state.2)
    }
    func testLeaseSurvivesAwaitAndSwitchWaitsForCompletion() async throws {
        let native = Native()
        let owner = BufferedModelOwnership { await native.unload($0) }
        let first = Task { try await owner.withEngine(.voicevox) { try await native.run(.voicevox, delay: 100_000_000) } }
        while await native.state().0 == 0 { await Task.yield() }
        let second = Task { try await owner.withEngine(.irodori) { try await native.run(.irodori) } }
        _ = try await first.value; _ = try await second.value
        let state = await native.state()
        XCTAssertFalse(state.2)
        XCTAssertEqual(state.3, ["begin-voicevox", "end-voicevox", "unload-voicevox", "begin-irodori", "end-irodori"])
    }
    func testPrefetchCannotBootstrapOrSwitchEngine() async throws {
        let native = Native()
        let owner = BufferedModelOwnership { await native.unload($0) }
        do { _ = try await owner.withEngine(.irodori, allowsSwitch: false) { try await native.run(.irodori) }; XCTFail() } catch is CancellationError {}
        _ = try await owner.withEngine(.voicevox) { try await native.run(.voicevox) }
        do { _ = try await owner.withEngine(.irodori, allowsSwitch: false) { try await native.run(.irodori) }; XCTFail() } catch is CancellationError {}
        let state = await native.state(); XCTAssertEqual(state.0, 1); XCTAssertEqual(state.1, 0)
    }
    func testCancelledNativeWorkIsReleasedBeforeNextEngine() async throws {
        let native = Native()
        let owner = BufferedModelOwnership { await native.unload($0) }
        let task = Task { try await owner.withEngine(.irodori) { try await native.run(.irodori, delay: 2_000_000_000) } }
        while await native.state().0 == 0 { await Task.yield() }
        task.cancel()
        do { _ = try await task.value; XCTFail() } catch is CancellationError {}
        _ = try await owner.withEngine(.voicevox) { try await native.run(.voicevox) }
        let state = await native.state(); XCTAssertFalse(state.2); XCTAssertEqual(state.1, 1)
    }
    func testLoadFailureCleansPartialModelAndCanRecover() async throws {
        let native = Native()
        let owner = BufferedModelOwnership { await native.unload($0) }
        do { _ = try await owner.withEngine(.irodori) { try await native.run(.irodori, fail: true) }; XCTFail() } catch {}
        _ = try await owner.withEngine(.voicevox) { try await native.run(.voicevox) }
        let state = await native.state(); XCTAssertFalse(state.2); XCTAssertEqual(state.1, 1)
    }
    func testCancellationDiscardsLateUninterruptibleResult() async throws {
        let native = Native()
        let owner = BufferedModelOwnership { await native.unload($0) }
        let task = Task {
            try await owner.withEngine(.irodori) {
                _ = try await native.run(.irodori)
                await withCheckedContinuation { continuation in
                    DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { continuation.resume() }
                }
                return 99
            }
        }
        while await native.state().0 == 0 { await Task.yield() }
        task.cancel()
        do { _ = try await task.value; XCTFail("stale result returned") } catch is CancellationError {}
        let state = await native.state(); XCTAssertEqual(state.1, 1)
    }
    func testIdleReleaseUnloadsWithoutNewSynthesis() async throws {
        let native = Native()
        let owner = BufferedModelOwnership(idleNanoseconds: 10_000_000) { await native.unload($0) }
        _ = try await owner.withEngine(.irodori) { try await native.run(.irodori) }
        let deadline = Date().addingTimeInterval(2)
        while await native.state().1 == 0, Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        let state = await native.state(); XCTAssertEqual(state.1, 1)
    }
}

extension BufferedModelOwnershipTest {
    private actor FailReleaseOnce {
        var first = true
        func release() throws {
            if first { first = false; throw NSError(domain: "fake-unload", code: 1) }
        }
    }
    func testUnloadFailureBlocksOtherEngineAndRetriesBeforeLoading() async throws {
        let native = Native()
        let failure = FailReleaseOnce()
        let owner = BufferedModelOwnership { engine in
            try await failure.release()
            await native.unload(engine)
        }
        _ = try await owner.withEngine(.voicevox) { try await native.run(.voicevox) }
        do { _ = try await owner.withEngine(.irodori) { try await native.run(.irodori) }; XCTFail() } catch {}
        let failed = await native.state(); XCTAssertEqual(failed.0, 1); XCTAssertFalse(failed.2)
        _ = try await owner.withEngine(.irodori) { try await native.run(.irodori) }
        let recovered = await native.state(); XCTAssertEqual(recovered.0, 2); XCTAssertEqual(recovered.1, 1); XCTAssertFalse(recovered.2)
    }
}

final class BufferedModelNativeIntegrationTest: XCTestCase {
    private func footprint() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        XCTAssertEqual(result, KERN_SUCCESS)
        return Double(info.phys_footprint) / 1048576
    }
    private func record(_ phase: String) async -> (VoicevoxCore.ModelLifecycleSnapshot, IrodoriRuntime.ModelSnapshot) {
        let vo = await VoicevoxCore.shared.modelLifecycleSnapshot()
        let ir = await IrodoriRuntime.shared.modelSnapshot()
        print("BUFFERED_NATIVE phase=\(phase) memoryMiB=\(footprint()) voLoaded=\(vo.loadedModels) voLoads=\(vo.loads) voUnloads=\(vo.unloads) irLoaded=\(ir.loaded) irLoads=\(ir.loads) irUnloads=\(ir.unloads) irVoices=\(ir.voices)")
        XCTAssertFalse(vo.loadedModels > 0 && ir.loaded)
        return (vo, ir)
    }
    func testExistingLocalModelsSwitchAndReferenceChangeKeepsMainModel() async throws {
        #if targetEnvironment(simulator)
        guard IrodoriRuntime.supportsCPUTest else { throw XCTSkip("DEBUG app required") }
        try await IrodoriRuntime.shared.withCPUForTesting { try await self.runNativeSwitch() }
        #else
        throw XCTSkip("Dedicated DEBUG simulator test only")
        #endif
    }
    func testSmallMFAndV5UseSameBundledVoiceThroughApp() async throws {
        #if targetEnvironment(simulator)
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let files = ["KotoIrodoriTestV4.gguf", "KotoIrodoriTestV5.gguf"].map { documents.appendingPathComponent($0) }
        guard files.allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }) else {
            throw XCTSkip("Stage the two local model files in the dedicated simulator")
        }
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: "IrodoriConfiguration")
        defer { if let previous { defaults.set(previous, forKey: "IrodoriConfiguration") } else { defaults.removeObject(forKey: "IrodoriConfiguration") } }
        let folder = IrodoriConfiguration.directory
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let links = files.map { folder.appendingPathComponent($0.lastPathComponent) }
        defer { links.forEach { try? FileManager.default.removeItem(at: $0) } }
        for (file, link) in zip(files, links) { try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file) }
        try await IrodoriRuntime.shared.withCPUForTesting {
            let text = "庭には鳥が来ました。「おはよう。」窓を開けると、冷たい風が部屋に入ってきました。"
            var voiceHash: String?
            for index in [0, 1, 0] {
                try IrodoriModelInstaller.validateNativeFile(links[index])
                let caps = try IrodoriVoiceCapabilities.inspect(model: links[index])
                XCTAssertEqual(caps.defaultSteps, index == 0 ? 4 : 10)
                IrodoriConfiguration(model: links[index].lastPathComponent).save()
                let audio = try await VoicevoxCore.shared.synthesizeBlock(text: text, styleId: IrodoriConfiguration.styleID)
                XCTAssertGreaterThan(audio.count, 2_000)
                let trace = await IrodoriRuntime.shared.successfulVoiceForTesting()
                XCTAssertEqual(trace["steps"], index == 0 ? "4" : "10")
                let currentVoice = try XCTUnwrap(trace["voiceSHA256"])
                if let voiceHash { XCTAssertEqual(currentVoice, voiceHash) } else { voiceHash = currentVoice }
            }
            var config = IrodoriConfiguration(model: links[1].lastPathComponent)
            config.save()
            let first = try IrodoriVoiceAssetStore.shared.resolve(voiceIdentifier: nil, configuration: config)
            config.v5Steps = 12
            config.save()
            let last = try IrodoriVoiceAssetStore.shared.resolve(voiceIdentifier: nil, configuration: config)
            XCTAssertNotEqual(first.signature, last.signature)
            XCTAssertEqual(last.playbackSteps, 12)
            let source = try await IrodoriRuntime.shared.generateVoiceSourceWithOwnedModel(.init(caption: "落ち着いた女性の声", text: "おはようございます。", seed: 42, steps: 8))
            XCTAssertGreaterThan(source.audio.count, 2_000)
            XCTAssertEqual(source.recipe?.steps, 8)
            XCTAssertNotNil(source.recipe?.effectiveFloatOptions["guidanceVoiceCaption"])
        }
        #else
        throw XCTSkip("Dedicated simulator test")
        #endif
    }

    private func runNativeSwitch() async throws {
        print("BUFFERED_NATIVE backend=CPU simulator-only; not a GPU peak-memory measurement")
        let model = FileManager.default.temporaryDirectory.appendingPathComponent("IrodoriNativeTestModel.gguf")
        guard FileManager.default.fileExists(atPath: model.path) else { throw XCTSkip("Provide existing local model in dedicated test app tmp; no download") }
        let defaults = UserDefaults.standard
        let old = defaults.object(forKey: "IrodoriConfiguration")
        defer { if let old { defaults.set(old, forKey: "IrodoriConfiguration") } else { defaults.removeObject(forKey: "IrodoriConfiguration") } }
        let dir = IrodoriConfiguration.directory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let name = "native-exclusion-" + UUID().uuidString
        let link = dir.appendingPathComponent(name + ".gguf")
        let refs = [dir.appendingPathComponent(name + "-a.wav"), dir.appendingPathComponent(name + "-b.wav")]
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: model)
        defer { try? FileManager.default.removeItem(at: link); for ref in refs { try? FileManager.default.removeItem(at: ref) } }
        for (i, ref) in refs.enumerated() {
            let pcm = (0..<48000).map { Float(sin(Double($0) * 2 * .pi * Double(220 + i * 110) / 48000) * 0.1) }
            try IrodoriRuntime.wav(pcm, rate: 48000).write(to: ref)
        }
        let core = VoicevoxCore.shared
        let dictionary = try XCTUnwrap(Bundle.main.path(forResource: "open_jtalk_dic_utf_8-1.11", ofType: nil))
        try await core.setUp(dictDirectoryPath: dictionary, voiceModelFilePaths: [VoicevoxTestVoiceModel.requirePath()])
        try await core.resumeAfterEngineSwitch()
        let styles = await core.styles
        let style = try XCTUnwrap(styles.first?.styleId)
        _ = try await core.synthesizeBlock(text: "朝です。", styleId: style)
        _ = await record("voicevox")
        var config = IrodoriConfiguration(model: link.lastPathComponent, reference: refs[0].lastPathComponent)
        config.save()
        let a = try await core.synthesizeBlock(text: "はい。", styleId: IrodoriConfiguration.styleID)
        XCTAssertGreaterThan(a.count, 44)
        let first = await record("irodori_reference_a")
        config.reference = refs[1].lastPathComponent; config.save()
        let b = try await core.synthesizeBlock(text: "はい。", styleId: IrodoriConfiguration.styleID)
        XCTAssertGreaterThan(b.count, 44)
        let second = await record("irodori_reference_b")
        XCTAssertEqual(first.1.loads, second.1.loads)
        XCTAssertEqual(second.1.voices, 2)
        let cancelling = Task { try await core.synthesizeBlock(text: String(repeating: "静かな朝です。", count: 20), styleId: IrodoriConfiguration.styleID) }
        let deadline = Date().addingTimeInterval(20)
        while !IrodoriRuntime.shared.hasActiveRequest, Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(IrodoriRuntime.shared.hasActiveRequest)
        cancelling.cancel()
        do { _ = try await cancelling.value; XCTFail("cancelled native result returned") } catch is CancellationError {}
        let cancelled = await record("irodori_cancelled_and_released")
        XCTAssertFalse(cancelled.1.loaded)
        _ = try await core.synthesizeBlock(text: "夜です。", styleId: style)
        let back = await record("voicevox_return")
        XCTAssertFalse(back.1.loaded)
        config.model = name + "-missing.gguf"; config.save()
        do { _ = try await core.synthesizeBlock(text: "はい。", styleId: IrodoriConfiguration.styleID); XCTFail("missing model accepted") } catch is IrodoriFailure {}
        let failed = await record("irodori_load_failed")
        XCTAssertEqual(failed.0.loadedModels, 0); XCTAssertFalse(failed.1.loaded)
        _ = try await core.synthesizeBlock(text: "再開します。", styleId: style)
        _ = await record("voicevox_recovered")
        try await core.suspendForEngineSwitch()
        try await core.resumeAfterEngineSwitch()
        _ = await record("stopped_and_unloaded")
    }
}

final class BufferedModelAdmissionTest: XCTestCase {
    private actor Engine: VoicevoxSynthesisEngine {
        var permissions: [String: Bool] = [:]
        func synthesizeBlock(request: VoicevoxSynthesisScheduler.Request) async throws -> Data {
            permissions[request.key] = request.allowsEngineSwitch
            return Data([1])
        }
        func synthesizeBlock(text: String, styleId: UInt32) async throws -> Data { Data([1]) }
        func snapshot() -> [String: Bool] { permissions }
    }
    private func storage(cached: Bool = false) -> VoicevoxSynthesisScheduler.Storage {
        .init(peekMemory: { _ in cached ? Data([7]) : nil }, peekDisk: { _, _ in nil },
              isOnDisk: { _, _ in false }, storeToMemory: { _, _ in }, storeToDisk: { _, _, _ in },
              onUnobservedError: { _, _ in })
    }
    func testOnlyPlaybackAndExplicitGenerationCanSwitchModels() async throws {
        let engine = Engine()
        let scheduler = VoicevoxSynthesisScheduler(engine: engine, storage: storage())
        func request(_ key: String) -> VoicevoxSynthesisScheduler.Request { .init(key: key, text: key, styleId: 0) }
        XCTAssertTrue(scheduler.enqueuePrefetch(blockIndex: 0, request: request("prefetch")))
        await scheduler.waitUntilDrained()
        _ = try await scheduler.resultForBackgroundFill(request: request("following"), destination: .init(novelID: "fake", chapterNumber: 1, isPermanent: false))
        _ = try await scheduler.resultForBackgroundFill(request: request("manual"), destination: .init(novelID: "fake", chapterNumber: 1, isPermanent: true))
        _ = try await scheduler.resultForPlayback(request: request("playback"))
        let permissions = await engine.snapshot()
        XCTAssertEqual(permissions, ["prefetch": false, "following": false, "manual": true, "playback": true])
    }
    func testCacheHitNeverRequestsModelOwnership() async throws {
        let engine = Engine()
        let scheduler = VoicevoxSynthesisScheduler(engine: engine, storage: storage(cached: true))
        let data = try await scheduler.resultForPlayback(request: .init(key: "cached-irodori", text: "fake", styleId: IrodoriConfiguration.styleID))
        XCTAssertEqual(data, Data([7]))
        let calls = await engine.snapshot(); XCTAssertTrue(calls.isEmpty)
    }
}

extension BufferedModelOwnershipTest {
    func testExistingVoicevoxLifetimeIsKeptButSwitchStillUnloads() async throws {
        let native = Native()
        let owner = BufferedModelOwnership(idleNanoseconds: 10_000_000, automaticallyReleasesVoicevox: false) { await native.unload($0) }
        _ = try await owner.withEngine(.voicevox) { try await native.run(.voicevox) }
        try await Task.sleep(nanoseconds: 30_000_000)
        let held = await native.state(); XCTAssertEqual(held.1, 0)
        _ = try await owner.withEngine(.irodori) { try await native.run(.irodori) }
        let switched = await native.state(); XCTAssertEqual(switched.1, 1)
    }
}


final class IrodoriSentencePerformanceTest: XCTestCase {
    func testBotchanRubyLoadAndNativeSplitPerformance() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "IrodoriBotchan", withExtension: "txt"))
        let voice = RealmSpeakerSetting(); voice.type = "IRODORI"; voice.locale = "ja-JP"
        let settings = StoryTextClassifier.StorySpeechSettings(defaultSpeaker: SpeakerSetting(from: voice), sectionConfigList: [], waitConfigList: [], speechModSettingList: [], isOverrideRubyEnabled: true, notRubyCharactorStringArray: "", isDisableNarouRuby: false)
        for run in 0..<8 {
            let start = Date()
            var story = Story(); story.content = try String(contentsOf: url, encoding: .utf8); story.novelID = "isolated-public-botchan"; story.chapterNumber = 1
            let loaded = Date()
            let prepared = StoryTextClassifier.PrepareStorySpeech(story: story, settings: settings)
            let blocks = StoryTextClassifier.CategorizeStoryText(prepared: prepared, withMoreSplitTargets: ["。", "、", "　", "\n"], moreSplitMinimumLetterCount: 200)
            let classified = Date()
            var chunkCount = 0
            for block in blocks {
                let text = block.speechText
                let chunks = IrodoriTextChunker.split(text: text)
                XCTAssertEqual(chunks.joined(), text)
                chunkCount += chunks.count
            }
            let end = Date()
            XCTAssertEqual(blocks.map { $0.displayText }.joined(), story.content)
            print("[IrodoriPerf] run=\(run) load_ms=\(loaded.timeIntervalSince(start)*1000) classify_ms=\(classified.timeIntervalSince(loaded)*1000) native_ms=\(end.timeIntervalSince(classified)*1000) total_ms=\(end.timeIntervalSince(start)*1000) blocks=\(blocks.count) split_calls=\(blocks.count) chunks=\(chunkCount) main=\(Thread.isMainThread)")
        }
    }
}

final class IrodoriSentenceChunkerTest: XCTestCase {
    private func blocks(_ content: String, mods: [NovelSpeaker.SpeechModSetting] = [], dialogue: Bool = false) -> [CombinedSpeechBlock] {
        let r = RealmSpeakerSetting(); r.type = "IRODORI"; r.voiceIdentifier = "narrator"; r.locale = "ja-JP"
        let d = RealmSpeakerSetting(); d.type = "IRODORI"; d.voiceIdentifier = "dialogue"; d.locale = "ja-JP"
        let settings = StoryTextClassifier.StorySpeechSettings(defaultSpeaker: SpeakerSetting(from: r), sectionConfigList: dialogue ? [SpeechSectionConfig(startText: "「", endText: "」", speakerSetting: SpeakerSetting(from: d))] : [], waitConfigList: [], speechModSettingList: mods, isOverrideRubyEnabled: true, notRubyCharactorStringArray: "", isDisableNarouRuby: false)
        var story = Story(); story.content = content; story.novelID = "isolated-sentence"; story.chapterNumber = 1
        return StoryTextClassifier.CategorizeStoryText(story: story, settings: settings, withMoreSplitTargets: ["。", "、", "　", "\n"], moreSplitMinimumLetterCount: 200)
    }
    func testMelosRubyBeforeBridegroomBoundaryInvestigation() throws {
        let content = "メロスは激怒した。必ず、かの|邪智暴虐(じゃちぼうぎゃく)の王を除かなければならぬと決意した。メロスには政治がわからぬ。メロスは、村の牧人である。笛を吹き、羊と遊んで暮して来た。けれども邪悪に対しては、人一倍に敏感であった。きょう未明メロスは村を出発し、野を越え山越え、十里はなれた|此(こ)のシラクスの市にやって来た。メロスには父も、母も無い。女房も無い。十六の、内気な妹と二人暮しだ。この妹は、村の或る律気な一牧人を、近々、|花婿(はなむこ)として迎える事になっていた。結婚式も間近かなのである。メロスは、それゆえ、花嫁の衣裳やら祝宴の御馳走やらを買いに、はるばる市にやって来たのだ。先ず、その品々を買い集め、それから都の大路をぶらぶら歩いた。メロスには竹馬の友があった。セリヌンティウスである。今は此のシラクスの市で、石工をしている。その友を、これから訪ねてみるつもりなのだ。久しく逢わなかったのだから、訪ねて行くのが楽しみである。歩いているうちにメロスは、まちの様子を怪しく思った。ひっそりしている。もう既に日も落ちて、まちの暗いのは当りまえだが、けれども、なんだか、夜のせいばかりでは無く、市全体が、やけに寂しい。のんきなメロスも、だんだん不安になって来た。路で逢った若い衆をつかまえて、何かあったのか、二年まえに此の市に来たときは、夜でも皆が歌をうたって、まちは賑やかであった|筈(はず)だが、と質問した。若い衆は、首を振って答えなかった。しばらく歩いて|老爺(ろうや)に逢い、こんどはもっと、語勢を強くして質問した。老爺は答えなかった。メロスは両手で老爺のからだをゆすぶって質問を重ねた。老爺は、あたりをはばかる低声で、わずか答えた。\n「王様は、人を殺します。」"
        let result = blocks(content)
        XCTAssertEqual(result.map { $0.displayText }.joined(), content)
        XCTAssertEqual(result[1].speechText.count, 54)
        XCTAssertEqual(result[1].speechBlockArray.map { $0.displayText.count }, [51, 3])
        XCTAssertEqual(IrodoriTextChunker.split(text: result[2].speechText).map { $0.count }, [75, 44])
        for (i, block) in result.enumerated() {
            print("[MelosBoundaryFixture] block=\(i) displayCount=\(block.displayText.count) speechCount=\(block.speechText.count) delay=\(block.delay) display=\(String(reflecting: block.displayText)) speech=\(String(reflecting: block.speechText))")
            for (j, piece) in block.speechBlockArray.enumerated() {
                print("[MelosBoundaryFixture] piece=\(i):\(j) mod=\(piece.isMod) display=\(String(reflecting: piece.displayText)) speech=\(String(reflecting: piece.speechText))")
            }
            for (j, chunk) in IrodoriTextChunker.split(text: block.speechText).enumerated() { print("[MelosBoundaryFixture] native=\(i):\(j) count=\(chunk.count) text=\(String(reflecting: chunk))") }
        }
    }
    func testMelosSentenceBoundariesAndRubyMapping() throws {
        let display = "\n　メロスは、単純な男であった。買い物を、背負ったままで、のそのそ王城にはいって行った。たちまち彼は、|巡邏(じゅんら)の警吏に捕縛された。調べられて、メロスの懐中からは短剣が出て来たので、騒ぎが大きくなってしまった。メロスは、王の前に引き出された。\n"
        let combined = blocks(display)
        XCTAssertEqual(combined.count, 1)
        let block = try XCTUnwrap(combined.first)
        let speech = display.replacingOccurrences(of: "|巡邏(じゅんら)", with: "じゅんら")
        XCTAssertEqual(block.displayText, display); XCTAssertEqual(block.speechText, speech)
        let mapping = (0...speech.unicodeScalars.count).map { block.ComputeDisplayLocationFrom(speechLocation: $0) }
        let chunks = IrodoriTextChunker.split(text: speech)
        XCTAssertEqual(chunks.map(\.count), [65, 56]); XCTAssertEqual(chunks.joined(), speech)
        XCTAssertTrue(chunks[0].hasSuffix("捕縛された。"))
        XCTAssertEqual(mapping, (0...speech.unicodeScalars.count).map { block.ComputeDisplayLocationFrom(speechLocation: $0) })
        print("[IrodoriSentenceExample] " + chunks.map { "\($0.count):\(String(reflecting: $0))" }.joined(separator: " | "))
    }
    func testSentencePriorityCommaFallbackAndSafeAtomicInput() throws {
        let sentence = String(repeating: "甲", count: 64) + "。" + String(repeating: "乙", count: 13) + "、" + String(repeating: "丙", count: 50)
        XCTAssertEqual(IrodoriTextChunker.split(text: sentence).first?.count, 65)
        let commas = String(repeating: String(repeating: "文", count: 29) + "、", count: 8)
        let chunks = IrodoriTextChunker.split(text: commas)
        XCTAssertEqual(chunks.joined(), commas); XCTAssertTrue(chunks.dropLast().allSatisfy { $0.hasSuffix("、") })
        XCTAssertEqual(IrodoriTextChunker.split(text: String(repeating: "語", count: 160)).map(\.count), [80, 80])
        XCTAssertEqual(IrodoriTextChunker.split(text: String(repeating: "語", count: 161)).map(\.count), [54, 54, 53])
        let replacement = String(repeating: "ながいよみ", count: 40)
        let converted = blocks("置換語", mods: [NovelSpeaker.SpeechModSetting(before: "置換語", after: replacement, isUseRegularExpression: false, targetSpeechEngineTypeArray: [.irodori])])
        XCTAssertEqual(converted.map(\.speechText).joined(), replacement)
        XCTAssertEqual(IrodoriTextChunker.split(text: converted.map(\.speechText).joined()).joined(), replacement)
    }
    func testUnicodeWhitespaceClosersDialogueAndPositions() throws {
        let texts = ["", " \n\t", String(repeating: "👨‍👩‍👧‍👦か\u{3099}😀", count: 50), String(repeating: "「台詞です。」\n　", count: 30), String(repeating: "長い一文、途中です、", count: 30)]
        for text in texts {
            let chunks = IrodoriTextChunker.split(text: text)
            XCTAssertEqual(chunks.joined(), text)
            var offset = 0
            for (index, chunk) in chunks.enumerated() {
                let line = IrodoriTrace.nativeInput(key: "unicode-key", voice: "test", index: index + 1, total: chunks.count, offset: offset, text: chunk)
                XCTAssertTrue(line.contains("inputUTF16=\(offset):\(chunk.utf16.count)")); offset += chunk.utf16.count
            }
            XCTAssertEqual(offset, text.utf16.count)
        }
        let text = "前文。\n「｜漢字《かんじ》を読む。" + String(repeating: "台詞。", count: 40) + "」後文。\n"
        let combined = blocks(text, dialogue: true)
        XCTAssertEqual(combined.map(\.displayText).joined(), text)
        XCTAssertTrue(combined.contains { $0.voiceIdentifier == "dialogue" })
        XCTAssertTrue(combined.contains { $0.voiceIdentifier == "narrator" })
        for block in combined {
            let before = block.GenerateSpeechTextFrom(displayLocation: 0)
            XCTAssertEqual(IrodoriTextChunker.split(text: before).joined(), before)
            XCTAssertEqual(block.GenerateSpeechTextFrom(displayLocation: 0), before)
        }
    }
}

extension IrodoriSentencePerformanceTest {
    func testPairedNativeSplitOnIdenticalRubyBlocks() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "IrodoriBotchan", withExtension: "txt"))
        var story = Story(); story.content = try String(contentsOf: url, encoding: .utf8)
        let r = RealmSpeakerSetting(); r.type = "IRODORI"
        let settings = StoryTextClassifier.StorySpeechSettings(defaultSpeaker: SpeakerSetting(from: r), sectionConfigList: [], waitConfigList: [], speechModSettingList: [], isOverrideRubyEnabled: true, notRubyCharactorStringArray: "", isDisableNarouRuby: false)
        let texts = StoryTextClassifier.CategorizeStoryText(story: story, settings: settings, withMoreSplitTargets: ["。", "、", "　", "\n"], moreSplitMinimumLetterCount: 200).map(\.speechText)
        for run in 0..<9 {
            for old in (run % 2 == 0 ? [true, false] : [false, true]) {
                let start = Date(); var count = 0
                for text in texts {
                    let chunks = old ? VoicevoxTextChunker.split(text: text, maxCharacterCount: 80, hardMaxCharacterCount: 80) : IrodoriTextChunker.split(text: text)
                    count += chunks.count
                }
                print("[IrodoriPairedPerf] run=\(run) old=\(old) ms=\(Date().timeIntervalSince(start)*1000) calls=\(texts.count) chunks=\(count)")
            }
        }
    }
}


extension IrodoriSentenceChunkerTest {
    func testPreviouslyAcceptedUnpunctuatedInputsKeepCharacterFallback() {
        for unit in ["語", "👨‍👩‍👧‍👦", "か\u{3099}"] {
            for count in [161, 1000, 10000] {
                let text = String(repeating: unit, count: count)
                let old = VoicevoxTextChunker.split(text: text, maxCharacterCount: 80, hardMaxCharacterCount: 80)
                let new = IrodoriTextChunker.split(text: text)
                XCTAssertEqual(old.joined(), text)
                XCTAssertEqual(new.joined(), text)
                XCTAssertTrue(new.allSatisfy { !$0.isEmpty && $0.count <= 100 })
                XCTAssertEqual(new.count, old.count)
            }
        }
    }
}

extension IrodoriSentenceChunkerTest {
    private var reportedBlankPrefixText: String {
        "\n\n\n　金持ちや有力貴族が怪我をしていた時や、病気の場合はすぐに無償で治療を申し出るが、旅先で病気の子供を連れた母親が、涙ながらに頼みこんでも治療を断り、魔王軍に村を焼かれ、家を失くした人たちが傷ついていても、平気で前を素通りしていく。"
    }
    func testReported118CharacterInputNeverSendsBlankNativeChunk() throws {
        let text = reportedBlankPrefixText
        XCTAssertEqual(text.count, 118)
        XCTAssertEqual(IrodoriTextChunker.split(text: text).map(\.count), [4, 83, 31], "Logical split remains unchanged")
        let inputs = IrodoriTextChunker.nativeInputs(text: text)
        XCTAssertEqual(inputs.map { $0.text.count }, [83, 31])
        XCTAssertEqual(inputs.map { $0.sourceUTF16Range }, [NSRange(location: 4, length: 83), NSRange(location: 87, length: 31)])
        XCTAssertTrue(inputs.allSatisfy { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        XCTAssertEqual(inputs.map(\.text).joined(), String(text.dropFirst(4)), "Every character of the actual paragraph must remain")
    }
    func testNativeInputWhitespaceRangesPreserveAllSpeakableSourceAndLimits() throws {
        let cases = ["\n\n　" + String(repeating: "本文、", count: 55),
                     String(repeating: "本文、", count: 45) + "\n\n\t　",
                     String(repeating: "前文。", count: 25) + String(repeating: "\n　 ", count: 100) + String(repeating: "後文。", count: 25),
                     String(repeating: "\r\n　\t ", count: 100) + "短文。😀",
                     String(repeating: "「台詞😀」か\u{3099}、", count: 35)]
        for text in cases {
            let inputs = IrodoriTextChunker.nativeInputs(text: text), raw = text as NSString
            XCTAssertEqual(IrodoriTextChunker.split(text: text).joined(), text)
            XCTAssertFalse(inputs.isEmpty)
            var end = 0
            for input in inputs {
                XCTAssertGreaterThanOrEqual(input.sourceUTF16Range.location, end)
                let gap = raw.substring(with: NSRange(location: end, length: input.sourceUTF16Range.location - end))
                XCTAssertTrue(gap.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                XCTAssertEqual(raw.substring(with: input.sourceUTF16Range), input.text)
                XCTAssertFalse(input.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                XCTAssertLessThanOrEqual(input.text.count, IrodoriTextChunker.safetyMaximum)
                end = NSMaxRange(input.sourceUTF16Range)
            }
            XCTAssertTrue(raw.substring(from: end).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            XCTAssertEqual(inputs.map(\.text).joined().unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) },
                           text.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) })
        }
    }
    func testNormalNativeInputsAndLogicalMappingsRemainUnchanged() throws {
        for text in ["普通の短文です。", String(repeating: "通常の文章です。", count: 35), String(repeating: "長い一文、", count: 50), String(repeating: "文", count: 401)] {
            let original = IrodoriTextChunker.split(text: text), inputs = IrodoriTextChunker.nativeInputs(text: text)
            XCTAssertEqual(inputs.map(\.text), original); XCTAssertEqual(inputs.map(\.text).joined(), text)
        }
        let classified = blocks(reportedBlankPrefixText)
        let before = classified.map { ($0.displayText, $0.speechText, $0.delay) }
        for block in classified { _ = IrodoriTextChunker.nativeInputs(text: block.speechText) }
        XCTAssertEqual(classified.map(\.displayText), before.map { $0.0 })
        XCTAssertEqual(classified.map(\.speechText), before.map { $0.1 })
        XCTAssertEqual(classified.map(\.delay), before.map { $0.2 })
        XCTAssertEqual(classified.map(\.displayText).joined(), reportedBlankPrefixText)
        XCTAssertEqual(IrodoriTextChunker.policyVersion, "sentence80-max100-boundary160-char-v2")
    }
    func testV5NovelBracketsKeepContentAndOffsetsWhilePreviewKeepsTags() throws {
        let text = "😀これは[注記]です。1<2>3 </emphasis> [stern, commanding]"
        let expected = "😀これは 注記 です。1 2 3  /emphasis   stern, commanding "
        let novel = IrodoriTextChunker.nativeInputs(text: text, literalV5Brackets: true)
        let preview = IrodoriTextChunker.nativeInputs(text: text)
        XCTAssertEqual(novel.map(\.text), [expected])
        XCTAssertEqual(preview.map(\.text), [text])
        XCTAssertEqual(novel.map(\.sourceUTF16Range), preview.map(\.sourceUTF16Range))
        XCTAssertEqual(expected.utf16.count, text.utf16.count)
        XCTAssertTrue(IrodoriTextChunker.nativeInputs(text: "[] <>", literalV5Brackets: true).isEmpty)
        let long = String(repeating: text + "。", count: 6)
        XCTAssertEqual(IrodoriTextChunker.nativeInputs(text: long, literalV5Brackets: true).map(\.sourceUTF16Range),
                       IrodoriTextChunker.nativeInputs(text: long).map(\.sourceUTF16Range))
    }
    func testV5NovelBracketCacheOnlyInvalidatesAffectedTakes() throws {
        let digest = String(repeating: "a", count: 64)
        let signature = IrodoriNovelSpeechText.modelSignature(digest, isV5: true)
        let unaffected = "普通の短文です。"
        let affected = "1<2>3 [注記]"
        XCTAssertEqual(VoicevoxDiskCacheStore.key(text: unaffected, preparedIrodoriSignature: signature),
                       VoicevoxDiskCacheStore.key(text: unaffected, preparedIrodoriSignature: digest))
        XCTAssertNotEqual(VoicevoxDiskCacheStore.key(text: affected, preparedIrodoriSignature: signature),
                          VoicevoxDiskCacheStore.key(text: affected, preparedIrodoriSignature: digest))
        XCTAssertEqual(IrodoriNovelSpeechText.modelSignature(digest, isV5: false), digest)
    }
    func testAllWhitespaceNativeInputNeverLoadsModelOrCallsNative() async throws {
        let runtime = IrodoriRuntime.shared
        let before = await runtime.modelSnapshot()
        for text in ["", " \t\r\n　", String(repeating: "\n　", count: 200)] {
            XCTAssertTrue(IrodoriTextChunker.nativeInputs(text: text).isEmpty)
            do { _ = try await runtime.synthesizeWithOwnedModel(text: text); XCTFail("Whitespace must not produce a WAV") }
            catch let error as IrodoriFailure { XCTAssertTrue(error.message.contains("empty after normalization")) }
            catch { XCTFail("Unexpected error \(error)") }
        }
        let after = await runtime.modelSnapshot()
        XCTAssertEqual(before.loads, after.loads); XCTAssertEqual(before.loaded, after.loaded)
    }
}


extension IrodoriSentenceChunkerTest {
    @MainActor func testCancelledWhitespaceRequestRemainsCancellation() async throws {
        var gate: CheckedContinuation<Void, Never>?
        let waiting = expectation(description: "request gated before runtime")
        let task = Task {
            await withCheckedContinuation { continuation in gate = continuation; waiting.fulfill() }
            return try await IrodoriRuntime.shared.synthesizeWithOwnedModel(text: " \n　")
        }
        await fulfillment(of: [waiting], timeout: 5)
        task.cancel(); gate?.resume()
        do { _ = try await task.value; XCTFail("Cancelled request must not return audio") }
        catch is CancellationError {}
        catch { XCTFail("Intentional cancellation became a synthesis error: \(error)") }
    }
}


extension IrodoriSentenceChunkerTest {
    func testWhitespaceWaitMetadataSurvivesNativeFilteringInvestigation() {
        for experimental in [false, true] {
        for seconds: Float in [0, 0.25, 1.5] {
            for target in ["\n", "\n\n", "　"] {
                for content in ["前文。" + target + "後文。", target + target, target + "本文。" + target] {
                    let r = RealmSpeakerSetting(); r.type = "IRODORI"; r.voiceIdentifier = "wait-fixture"
                    let speaker = SpeakerSetting(from: r)
                    let settings = StoryTextClassifier.ResolveSpeechWaitSettings(waitConfigList: [SpeechWaitConfig(targetText: target, delayTimeInSec: seconds)], useExperimentalWait: experimental)
                    let result = StoryTextClassifier.CategorizeStoryText(content: content, withMoreSplitTargets: [], moreSplitMinimumLetterCount: Int.max, defaultSpeaker: speaker, sectionConfigList: [], waitConfigList: settings.waitConfigs, sortedSpeechModArray: settings.mods)
                    XCTAssertEqual(result.map(\.displayText).joined(), content)
                    XCTAssertEqual(result.map(\.speechText).joined(), content)
                    let expectedCount = content.components(separatedBy: target).count - 1
                    XCTAssertEqual(result.reduce(0.0) { $0 + $1.delay }, Double(seconds) * Double(expectedCount), accuracy: 0.000001)
                    let before = result.map(\.delay)
                    for block in result {
                        let inputs = IrodoriTextChunker.nativeInputs(text: block.speechText)
                        XCTAssertTrue(inputs.allSatisfy { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
                    }
                    XCTAssertEqual(result.map(\.delay), before)
                }
            }
        }
    }
    }
    func testExperimentalWaitUsesExplicitDelayForIrodori() {
        let config = SpeechWaitConfig(targetText: "\n\n", delayTimeInSec: 1.5)
        let resolved = StoryTextClassifier.ResolveSpeechWaitSettings(waitConfigList: [config], useExperimentalWait: true)
        XCTAssertTrue(resolved.waitConfigs[0].targetSpeechEngineTypeArray.isApplied(to: .irodori))
        XCTAssertTrue(resolved.mods.allSatisfy { !$0.targetSpeechEngineTypeArray.isApplied(to: .irodori) })
        let r = RealmSpeakerSetting(); r.type = "IRODORI"
        let text = "前文。\n\n後文。"
        let result = StoryTextClassifier.CategorizeStoryText(content: text, withMoreSplitTargets: [], moreSplitMinimumLetterCount: Int.max, defaultSpeaker: SpeakerSetting(from: r), sectionConfigList: [], waitConfigList: resolved.waitConfigs, sortedSpeechModArray: resolved.mods)
        XCTAssertEqual(result.map(\.speechText).joined(), text)
        XCTAssertEqual(result.reduce(0.0) { $0 + $1.delay }, 1.5)
    }
}

final class SynthesisActivityIndicatorTest: XCTestCase {
    func testNestedJobsAndFailuresKeepIndependentTokens() throws {
        let baseline = ActivityIndicatorManager.synthesisCount
        ActivityIndicatorManager.enable(id: "indicator-network-fixture")
        defer { ActivityIndicatorManager.disable(id: "indicator-network-fixture") }
        ActivityIndicatorManager.withSynthesis {
            XCTAssertEqual(ActivityIndicatorManager.synthesisCount, baseline + 1)
            ActivityIndicatorManager.withSynthesis { XCTAssertEqual(ActivityIndicatorManager.synthesisCount, baseline + 2) }
            XCTAssertEqual(ActivityIndicatorManager.synthesisCount, baseline + 1)
        }
        XCTAssertThrowsError(try ActivityIndicatorManager.withSynthesis { throw CancellationError() } as Void)
        XCTAssertEqual(ActivityIndicatorManager.synthesisCount, baseline)
        XCTAssertTrue(ActivityIndicatorManager.isEnable(id: "indicator-network-fixture"))
    }
    func testConcurrentJobsCannotHideOneAnotherWhenFirstFinishes() async {
        let baseline = ActivityIndicatorManager.synthesisCount
        let startedA = expectation(description: "A started"), startedB = expectation(description: "B started")
        let endedA = expectation(description: "A ended"), endedB = expectation(description: "B ended")
        let releaseA = DispatchSemaphore(value: 0), releaseB = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { ActivityIndicatorManager.withSynthesis { startedA.fulfill(); _ = releaseA.wait(timeout: .now() + 5) }; endedA.fulfill() }
        DispatchQueue.global().async { ActivityIndicatorManager.withSynthesis { startedB.fulfill(); _ = releaseB.wait(timeout: .now() + 5) }; endedB.fulfill() }
        await fulfillment(of: [startedA, startedB], timeout: 3)
        XCTAssertEqual(ActivityIndicatorManager.synthesisCount, baseline + 2)
        releaseA.signal(); await fulfillment(of: [endedA], timeout: 3)
        XCTAssertEqual(ActivityIndicatorManager.synthesisCount, baseline + 1)
        releaseB.signal(); await fulfillment(of: [endedB], timeout: 3)
        XCTAssertEqual(ActivityIndicatorManager.synthesisCount, baseline)
    }
}

#if !os(watchOS) && !targetEnvironment(macCatalyst)
// Console diagnostics intentionally do not depend on the app DEBUG flag.
final class IrodoriAllocationTraceTest: XCTestCase {
    func testFieldsSeparateActualDownloadsFromLegacyBadgeWithoutSensitiveNames() {
        let sample = IrodoriAllocationTrace.Snapshot(footprint: 10, virtual: 20, available: 30,
            metalAllocated: 40, metalRecommended: 50, downloads: 2, badge: 0)
        let id = UUID().uuidString
        let line = IrodoriAllocationTrace.line(phase: "runtime.model_load_begin", request: id, owner: "o7",
            model: String(repeating: "a", count: 64), modelBytes: 1920321792, sample: sample)
        XCTAssertTrue(line.hasPrefix("[IrodoriFlow] allocation.memory "))
        for field in ["request="+id, "ownership=o7", "model=aaaaaaaaaaaa", "model_bytes=1920321792", "footprint_bytes=10", "virtual_bytes=20", "available_bytes=30", "metal_allocated_bytes=40", "download_actual_active=2", "download_badge=0", "legacy_badge_pause=false"] { XCTAssertTrue(line.contains(field),field) }
        let invalid = IrodoriAllocationTrace.line(phase:"runtime.failure", request:"private/path", model:"/private/user/model.gguf", sample:sample)
        XCTAssertFalse(invalid.contains("/private")); XCTAssertFalse(invalid.contains("private/path")); XCTAssertTrue(invalid.contains("model=unknown")); XCTAssertTrue(invalid.contains("request=invalid"))
    }
    func testUnavailableDeviceAndQueueAreExplicitUnknownNotZero() {
        let sample = IrodoriAllocationTrace.Snapshot()
        let line = IrodoriAllocationTrace.line(phase:"engine.unload_end",sample:sample)
        for field in ["download_actual_active=unknown", "download_badge=unknown", "legacy_badge_pause=unknown", "metal_allocated_bytes=unknown", "footprint_bytes=unknown"] { XCTAssertTrue(line.contains(field)) }
        var badgeOnly = sample; badgeOnly.downloads = 0; badgeOnly.badge = 3
        let mismatch = IrodoriAllocationTrace.line(phase:"download.stop_requested",sample:badgeOnly)
        XCTAssertTrue(mismatch.contains("download_actual_active=0")); XCTAssertTrue(mismatch.contains("legacy_badge_pause=true"))
    }
    func testSnapshotCanReadPublicCountersOnWorkerWithoutMainDispatch() async throws {
        let start = ProcessInfo.processInfo.systemUptime
        let samples = await Task.detached { (0..<10).map { _ in IrodoriAllocationTrace.snapshot() } }.value
        XCTAssertEqual(samples.count,10)
        XCTAssertNotNil(samples.first?.footprint); XCTAssertNotNil(samples.first?.virtual)
        print("AllocationSnapshotFixture ten_samples_seconds=\(ProcessInfo.processInfo.systemUptime-start)")
    }
    private actor Recorder {
        var values: [String?] = []
        func append(_ value: String?) { values.append(value) }
        func result() -> [String?] { values }
    }
    func testTaskLocalMatchesOperationAndUnloadAndDoesNotLeakOnFailure() async throws {
        let recorder = Recorder()
        let owner = BufferedModelOwnership { _ in await recorder.append(IrodoriAllocationTrace.ownershipID) }
        try await IrodoriAllocationTrace.$ownershipID.withValue("outer") {
            _ = try await owner.withEngine(.irodori) { XCTAssertEqual(IrodoriAllocationTrace.ownershipID,"o1");return 1 }
            XCTAssertEqual(IrodoriAllocationTrace.ownershipID,"outer")
            do {
                _ = try await owner.withEngine(.voicevox) { () async throws -> Int in
                    XCTAssertEqual(IrodoriAllocationTrace.ownershipID,"o2")
                    throw NSError(domain:"synthetic-native-failure",code:1)
                }
                XCTFail("Expected fixture failure")
            } catch {}
            XCTAssertEqual(IrodoriAllocationTrace.ownershipID,"outer")
        }
        XCTAssertNil(IrodoriAllocationTrace.ownershipID)
        let values = await recorder.result(); XCTAssertEqual(values,["o2","o2"])
    }
}
#endif

#if !os(watchOS) && !targetEnvironment(macCatalyst)
extension IrodoriAllocationTraceTest {
    func testUpgradedLibraryMatchesHeaderAndReturnsInvalidLoad() {
        XCTAssertEqual(String(cString: speech_version()), "0.19.0")
        XCTAssertEqual(speech_api_version_major(), 4)
        XCTAssertEqual(speech_api_version_minor(), 7)
        var model: OpaquePointer? = OpaquePointer(bitPattern: 1)
        let status = speech_model_load(nil, nil, &model)
        XCTAssertNotEqual(status, SPEECH_OK)
        XCTAssertNil(model)
        speech_model_free(model)
    }
    func testVMAccountingFieldsRemainIndependentAndConsoleOnly() {
        let sample = IrodoriAllocationTrace.Snapshot(footprint: 10, virtual: 20, available: 30,
            metalAllocated: 40, metalRecommended: 50, downloads: 0, badge: 0,
            resident: 60, vmInternal: 70, vmExternal: 80, vmReusable: 90, vmCompressed: 100, vmDevice: 110)
        let line = IrodoriAllocationTrace.line(phase: "voicevox.vvm_load_begin", sample: sample)
        for field in ["vm_resident_bytes=60", "vm_internal_bytes=70", "vm_external_bytes=80", "vm_reusable_bytes=90", "vm_compressed_bytes=100", "vm_device_bytes=110", "footprint_bytes=10", "metal_allocated_bytes=40"] {
            XCTAssertTrue(line.contains(field))
        }
    }
}

#endif

#if !os(watchOS) && !targetEnvironment(macCatalyst)
extension IrodoriAllocationTraceTest {
    func testSystemVMQueriesOnlyForAllocationFailureAndKeepsPageCategoriesSeparate() {
        var calls = 0
        let sample = IrodoriAllocationTrace.HostVMSnapshot(queryResult: 0, pageSizeResult: 0,
            pageSize: 16384, returnedCount: 40, free: 100, active: 200, inactive: 300, wired: 400,
            speculative: 25, purgeable: 30, compressor: 50, internalPages: 600, externalPages: 700)
        for status in [SPEECH_OK, SPEECH_CANCELLED] {
            XCTAssertNil(IrodoriAllocationTrace.systemVMFailureLine(status: status, phase: "fixture", request: nil, owner: nil) { calls += 1; return sample })
        }
        XCTAssertEqual(calls, 0)
        let line = IrodoriAllocationTrace.systemVMFailureLine(status: SPEECH_ERROR_OUT_OF_MEMORY, phase: "synthesis", request: "r1", owner: "o2") { calls += 1; return sample }
        XCTAssertEqual(calls, 1)
        for field in ["status=-6", "request=r1", "ownership=o2", "host_free_pages=100", "host_speculative_pages=25", "host_compressor_storage_pages=50", "host_page_size_bytes=16384", "host_free_includes_speculative=true", "host_categories_not_additive=true", "allocatable_memory_estimate=none", "available_bytes_scope=process_dirty_limit_remaining"] { XCTAssertTrue(line?.contains(field) == true, field) }
        let unknown = IrodoriAllocationTrace.HostVMSnapshot(queryResult: 5, pageSizeResult: 5,
            pageSize: nil, returnedCount: 0, free: nil, active: nil, inactive: nil, wired: nil,
            speculative: nil, purgeable: nil, compressor: nil, internalPages: nil, externalPages: nil)
        let failed = IrodoriAllocationTrace.systemVMFailureLine(status: SPEECH_ERROR_OUT_OF_MEMORY, phase: "model_load", request: "private/path", owner: nil) { unknown }
        XCTAssertTrue(failed?.contains("host_query_result=5") == true)
        XCTAssertTrue(failed?.contains("host_free_pages=unknown") == true)
        XCTAssertTrue(failed?.contains("request=invalid") == true)
        XCTAssertFalse(failed?.contains("private/path") == true)
    }
    func testPublicHostVMSnapshotCanBeReadOnWorkerWithoutAllocatingModel() async {
        let sample = await Task.detached { IrodoriAllocationTrace.hostVMSnapshot() }.value
        XCTAssertEqual(sample.queryResult, KERN_SUCCESS)
        XCTAssertEqual(sample.pageSizeResult, KERN_SUCCESS)
        XCTAssertNotNil(sample.free)
        XCTAssertTrue((sample.pageSize ?? 0) > 0)
        print("HostVMFixture result=\(sample.queryResult) page_size=\(sample.pageSize ?? 0) returned_count=\(sample.returnedCount)")
    }
}
#endif
