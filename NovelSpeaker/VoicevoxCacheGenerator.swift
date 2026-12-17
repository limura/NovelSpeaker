//
//  VoicevoxCacheGenerator.swift
//  NovelSpeaker
//
//  利用者が明示的に指示して、音声キャッシュを前から順に作っていく役。
//
//  「端末を起動しっぱなしにして放置しておく」使い方を前提にしている。
//  iOS から短時間だけ割り当てられる背面実行(BGProcessingTask)で作る方式は、
//  実行されない夜もあって主役にはできないので、まずはこちらを作る。
//  (こちらで作った資産はそのまま背面生成でも使えるが、逆は成り立たない)
//
//  開始位置は「今の再生位置」から。1ページ目から作られても
//  「100ページ目まではもう聴いた」という状況では役に立たないため。
//

import Foundation
#if !os(watchOS)
import UIKit
import RealmSwift

final class VoicevoxCacheGenerator {

    static let shared = VoicevoxCacheGenerator()

    /// 進捗が変わった事を画面へ知らせる。
    static let progressDidChangeNotification = Notification.Name("NovelSpeaker.VoicevoxCacheGenerator.progressDidChange")

    /// 誰が始めた生成か。止め方と、途中で待つ条件が変わる。
    enum Mode {
        /// 利用者が明示的に始めた(端末を放置しておく前提)。
        case manual
        /// 読み上げ中に、貯金が心細いので自動で作り足している。
        case followingPlayback
    }

    enum StopReason {
        case finished
        case stoppedByUser
        /// 読み上げに追従して走っていた分が、こちらの判断で止まった。
        ///
        /// 以前はこれも `.stoppedByUser` として「生成を止めました」と記録していた。
        /// 実機ログで91分の間に160回この行が並んだのに、**利用者は何も止めておらず**、
        /// どの条件で止まったのかもログからは特定できなかった。理由を持たせる。
        case stoppedAutomatically(String)
        case limitReached(VoicevoxCacheLimits.StopCause)
        case failed(String)

        var message: String {
            switch self {
            case .finished: return "最後まで作り終えました"
            case .stoppedByUser: return "生成を止めました"
            case .stoppedAutomatically(let text): return "裏での作り足しを止めました(\(text))"
            case .limitReached(let cause): return cause.message
            case .failed(let text): return "生成に失敗したため止めました(\(text))"
            }
        }
    }

    /// 画面上部の活動インジケータ(小説の更新確認でも使っている物)に出すための識別子。
    /// どの画面にいても「今CPUを使っている」事が分かるようにする。

    private let lock = NSLock()
    // Serialize admission of the one-shot job with ordinary starts and stops.
    private let commandLock = NSRecursiveLock()
    private var boundedDialogueRevision: ManualDialogueRevision?
    private var lockedIrodoriFill: LockedIrodoriPlaybackFill?
    struct ManualDialogueRevision: Equatable {
        let assignments:ManualDialoguePlaybackObservation.Inputs
        let detectionRule:DialogueDetectionRule
        init(realm:Realm,novelID:String) {
            assignments=ManualDialoguePlaybackObservation.inputs(realm:realm,novelID:novelID)
            detectionRule=DialogueRuleStore.effective(realm:realm,novelID:novelID)
        }
        func hasChanged(realm:Realm,novelID:String)->Bool {
            self != Self(realm:realm,novelID:novelID)
        }
    }
    private var task: Task<Void, Never>?
    private var runningNovelIDUnsafe: String?
    private var runningModeUnsafe: Mode = .manual
    private var progressUnsafe: VoicevoxCacheGenerationProgress?
    private var lastStopReasonUnsafe: StopReason?
    /// stop() を呼んだ側が申告した停止理由。
    /// 実際に止まる(run が抜ける)のは非同期なので、ここに預けて finish で拾う。
    private var requestedStopReasonUnsafe: StopReason?
    /// 何回目の生成か。**古い生成の後始末が、新しい生成の状態を消さないようにするため。**
    ///
    /// stop() は runningNovelID をその場で nil にするが、走っている Task は
    /// 次の打ち切り確認まで(1ブロックの合成が終わるまで=数十秒)止まらない。
    /// その間に自動生成が「動いていない」と判断して start() し直すと、
    /// **後から古い方の finish() が来て、新しい方の runningNovelID と
    /// インジケータを消してしまう。**
    ///
    /// 2026-08-22 の実機で実際にこうなった。生成は続いていて端末も熱いのに、
    /// インジケータが出ず、本文画面の「V」も塗り潰されず、押すと
    /// 「生成を開始しますか」と訊かれる、という状態だった。
    private var runSerialUnsafe = 0
    /// 進捗表示を組み立てる時に使う、生成中ずっと変わらない情報。
    private var lastChapterNumberUnsafe: Int?

    private init() {}

    var runningNovelID: String? {
        lock.lock(); defer { lock.unlock() }
        return runningNovelIDUnsafe
    }

    var isRunning: Bool { return runningNovelID != nil }

    var runningMode: Mode {
        lock.lock(); defer { lock.unlock() }
        return runningModeUnsafe
    }

    var progress: VoicevoxCacheGenerationProgress? {
        lock.lock(); defer { lock.unlock() }
        return progressUnsafe
    }

    var lastStopReason: StopReason? {
        lock.lock(); defer { lock.unlock() }
        return lastStopReasonUnsafe
    }

    // MARK: - 開始と停止

    func start(novelID: String, mode: Mode = .manual) {
        start(novelID: novelID, mode: mode, throughChapter: nil)
    }

    func startFollowingPlayback(novelID: String, session: VoicevoxSynthesisSession) {
        guard VoicevoxCore.shared.isSynthesisSessionCurrent(session) else { return }
        start(novelID: novelID, mode: .followingPlayback, throughChapter: nil, playbackSession: session)
    }

    /// One job only. Never interrupt another cache generation or opt the book
    /// into persistent cache generation beyond the authorized boundary.
    struct AfterAIStats {
        var created=0
        var cached=0
        var failed=0
        var unavailablePages=0
        var lastPreparedChapter:Int?
        var missingModelCount=0

        func outcome(_ reason:StopReason) -> (title:String,detail:String) {
            let count=String(format:NSLocalizedString("AfterAI_AudioCounts",value:"Created %lld. Already cached %lld. Failed %lld.",comment:""),Int64(created),Int64(cached),Int64(failed))
            if case .finished=reason {
                if failed>0 || unavailablePages>0 {
                    let missing = unavailablePages>0 ? "\n"+String(format:NSLocalizedString("AfterAI_AudioMissingPages",value:"Pages that could not be read: %lld.",comment:""),Int64(unavailablePages)) : ""
                    let note=missingModelCount>0 ? "\n"+NSLocalizedString("AfterAI_AudioMissingVoiceModel",value:"Some selected VOICEVOX voice models are not installed.",comment:"") : ""
                    let title=created+cached>0
                        ? NSLocalizedString("AfterAI_AudioPartial",value:"Some audio could not be prepared",comment:"")
                        : NSLocalizedString("AfterAI_AudioFailed",value:"Audio could not be prepared",comment:"")
                    return (title,count+missing+note)
                }
                if created==0 {
                    let detail = cached>0 ? NSLocalizedString("AfterAI_AudioCached",value:"All eligible audio was already cached.",comment:"")
                        : NSLocalizedString("AfterAI_AudioNoEligible",value:"There was no audio eligible for pre-generation.",comment:"")
                    return (NSLocalizedString("AfterAI_AudioNoWork",value:"No new audio to prepare",comment:""),detail)
                }
                let coverage=lastPreparedChapter.map { chapter in
                    String(format:NSLocalizedString("AfterAI_AudioThroughPage",value:"Eligible audio through page %lld is ready.",comment:""),Int64(chapter))+"\n"
                } ?? ""
                return (NSLocalizedString("AfterAI_AudioFinished",value:"Audio pre-generation complete",comment:""),coverage+count)
            }
            return (NSLocalizedString("AfterAI_AudioStopped",value:"Audio pre-generation stopped",comment:""),reason.message+"\n"+count)
        }
    }

    struct AfterAIPageProgress {
        let chapter:Int
        let lastChapter:Int
        /// A checked cache hit or a completed synthesis attempt advances this
        /// counter. The terminal result reports saved and failed separately.
        let processed:Int
        let eligible:Int

        var percent:Int {
            guard eligible>0 else{return 0}
            if processed>=eligible {return 100}
            return min(99, Int((Double(max(0,processed))/Double(eligible))*100))
        }

        var message:String {
            String(format:NSLocalizedString("AfterAI_AudioPageProgress",value:"Page %lld/%lld %lld%%",comment:""),
                   Int64(chapter),Int64(lastChapter),Int64(percent))
        }
    }

    enum AfterAIEvent {
        case chapter(AfterAIPageProgress)
        case terminal(title:String,detail:String)
    }

    @MainActor func startAfterAI(novelID:String,throughChapter:Int?,report:@escaping @MainActor (AfterAIEvent)->Void) {
        func notStarted(_ reason:String) {
            report(.terminal(title:NSLocalizedString("AfterAI_AudioNoWork",value:"No new audio to prepare",comment:""),detail:reason))
        }
        guard let throughChapter,throughChapter>0 else {
            return notStarted(NSLocalizedString("AfterAI_AudioNoPage",value:"This run processed no pages for speaker assignment.",comment:""))
        }
        guard UIApplication.shared.applicationState == .active else {
            return notStarted(NSLocalizedString("AfterAI_AudioInactive",value:"The app was not in the foreground.",comment:""))
        }
        start(novelID:novelID,mode:.manual,throughChapter:throughChapter,report:report)
    }

    func startLockedIrodoriFill(_ fill: LockedIrodoriPlaybackFill) {
        start(novelID: fill.novelID, mode: .followingPlayback, throughChapter: nil, lockedFill: fill)
    }

    func stopLockedIrodoriFill() {
        #if !targetEnvironment(macCatalyst)
        releaseLockedPreparationObservationWhenIdle()
        #endif
        commandLock.lock(); defer { commandLock.unlock() }
        guard lockedIrodoriFill != nil else { return }
        stop(reason: .stoppedAutomatically(NSLocalizedString("IrodoriL10n_Irodori_background_transition", comment: "")))
    }

    static func sessionForGeneration(mode: Mode, playbackSession: VoicevoxSynthesisSession?,
                                     lockedFill: LockedIrodoriPlaybackFill? = nil,
                                     freshSession: @autoclosure () -> VoicevoxSynthesisSession) -> VoicevoxSynthesisSession {
        if let lockedFill { return lockedFill.session }
        // The playback frontier compares the complete session, not only its
        // scheduler generation. Keep that check strict across seek/restart.
        if mode == .followingPlayback, let playbackSession { return playbackSession }
        return freshSession()
    }

    private func start(novelID:String,mode:Mode,throughChapter:Int?,report:(@MainActor (AfterAIEvent)->Void)?=nil,
                       lockedFill: LockedIrodoriPlaybackFill? = nil,
                       playbackSession: VoicevoxSynthesisSession? = nil) {
        commandLock.lock();defer{commandLock.unlock()}
        func reject(_ reason:String) {
            guard let report else{return}
            DispatchQueue.main.async {
                report(.terminal(title:NSLocalizedString("AfterAI_AudioNotStarted",value:"Audio pre-generation did not start",comment:""),detail:reason))
            }
        }
        guard StorefrontFeaturePolicy.allowsOptionalFeatures else {
            return reject(NSLocalizedString("AfterAI_AudioNotStarted",value:"Audio pre-generation did not start",comment:""))
        }
        var initialDialogueRevision:ManualDialogueRevision?
        if let throughChapter {
            guard !isRunning else {
                return reject(NSLocalizedString("AfterAI_AudioBusy",value:"Another audio generation is in progress.",comment:""))
            }
            let admission=RealmUtil.RealmBlock { realm -> (Int,ManualDialogueRevision?)? in
                guard let novel=RealmNovel.SearchNovelWith(realm:realm,novelID:novelID) else{return nil}
                let chapter=novel.readingChapterNumber ?? 1
                guard chapter<=throughChapter else{return (chapter,nil)}
                return (chapter,ManualDialogueRevision(realm:realm,novelID:novelID))
            }
            guard let (chapter,revision)=admission else {
                return reject(NSLocalizedString("AfterAI_AudioMissingBook",value:"The book could not be opened.",comment:""))
            }
            guard let revision else {
                let reason=String(format:NSLocalizedString("AfterAI_AudioPastEnd",value:"The reading position (page %lld) is past the last processed page (%lld).",comment:""),Int64(chapter),Int64(throughChapter))
                return reject(reason)
            }
            initialDialogueRevision=revision
        }
        guard VoicevoxCore.shared.isAcceptingSynthesisRequests else {
            return reject(NSLocalizedString("AfterAI_AudioUnavailable",value:"The audio engine is not accepting requests.",comment:""))
        }
        // Never replace a manual generation or repeatedly requeue a locked one.
        if lockedFill != nil && isRunning { return }
        let session = Self.sessionForGeneration(mode: mode, playbackSession: playbackSession, lockedFill: lockedFill,
                                                freshSession: VoicevoxCore.shared.newSynthesisSession())
        stop()
        lockedIrodoriFill = lockedFill
        boundedDialogueRevision=initialDialogueRevision
        // 前回の小説の物が残っていると、鍵が食い違って全部作り直しになる。
        if lockedFill == nil {
            pagePreparationLock.lock()
            resetPagePreparation()
            lockedPageMemo.clear()
            pagePreparationLock.unlock()
        }
        if throughChapter==nil {VoicevoxCacheGenerationState.shared.setEnabled(true, novelID: novelID)}
        // 前の生成がまだ止まりきっていない事がある。必ず打ち切っておく。
        task?.cancel()
        lock.lock()
        runSerialUnsafe += 1
        let serial = runSerialUnsafe
        runningNovelIDUnsafe = novelID
        runningModeUnsafe = mode
        progressUnsafe = nil
        lastChapterNumberUnsafe = nil
        lastStopReasonUnsafe = nil
        lock.unlock()
        #if DEBUG && !targetEnvironment(macCatalyst)
        print("[IrodoriFlow] autogen.start t=\(Date().timeIntervalSince1970) serial=\(serial) mode=\(mode) session=\(session) foreground=\(IrodoriRuntime.shared.canGenerate)")
        #endif
        if mode == .manual {
            // 「放置しておけば作れている」ためには画面を消させない。
            // 消えると背面に落ち、スレッド数が1に絞られて生成が何倍も遅くなる。
            //
            // 読み上げ中の自動生成では触らない。画面を点けっぱなしにするかどうかは
            // 読み上げ側の設定(isNeedDisableIdleTimerWhenSpeechTime)が決めている事なので、
            // ここで横から書き換えるべきではない。
            setIdleTimerDisabled(true)
        }

        // UI sees the running state immediately. The worker publishes the
        // first page's counts before synthesis, from its own prepared targets.
        if lockedFill == nil { observeManualSettings(novelID:novelID,serial:serial) }
        notifyProgressChanged()

        task = Task(priority: .utility) { [weak self] in
            guard let self = self else { return }
            var stats=AfterAIStats()
            let reason: StopReason
            #if !targetEnvironment(macCatalyst)
            if let lockedFill { reason = await self.runLockedIrodoriFill(lockedFill, serial: serial) }
            else { reason = await self.run(novelID: novelID, session: session, throughChapter: throughChapter, serial: serial, stats: &stats, report: report) }
            #else
            reason = await self.run(novelID: novelID, session: session, throughChapter: throughChapter, serial: serial, stats: &stats, report: report)
            #endif
            let effective=self.finish(reason: reason, serial: serial,reportInLegacyLog:report==nil)
            if let report {
                let result=stats.outcome(effective)
                await report(.terminal(title:result.title,detail:result.detail))
            }
        }
    }

    /// - Parameter reason: 止める理由。省略すると利用者が止めたものとして扱う。
    ///   `run()` は打ち切りを一律 `.stoppedByUser` として返してくるので、
    ///   誰がなぜ止めたのかはここでしか分からない。
    func stop(reason: StopReason? = nil) {
        commandLock.lock();defer{commandLock.unlock()}
        lock.lock()
        requestedStopReasonUnsafe = reason
        #if DEBUG && !targetEnvironment(macCatalyst)
        print("[IrodoriFlow] autogen.cancel t=\(Date().timeIntervalSince1970) serial=\(runSerialUnsafe) reason=\(String(describing: reason)) foreground=\(IrodoriRuntime.shared.canGenerate)")
        #endif
        lock.unlock()
        lockedIrodoriFill?.cancel()
        lockedIrodoriFill = nil
        task?.cancel()
        task = nil
        boundedDialogueRevision=nil
        let wasRunning = runningNovelID != nil
        let wasManual = runningMode == .manual
        lock.lock()
        runningNovelIDUnsafe = nil
        lock.unlock()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.runningNovelID == nil else { return }
            self.manualSettingTokens.removeAll()
        }
        preparedPages.removeAll()
        if wasRunning {
            if wasManual { setIdleTimerDisabled(false) }
            notifyProgressChanged()
        }
    }

    /// 読み上げに追従して自動で走っている分だけを止める。
    /// 利用者が明示的に始めた生成は、読み上げを止めても続ける。
    /// - Parameter reason: なぜ止めるのか(ログに残る)。
    func stopIfFollowingPlayback(reason: String) {
        #if !targetEnvironment(macCatalyst)
        releaseLockedPreparationObservationWhenIdle()
        #endif
        commandLock.lock();defer{commandLock.unlock()}
        guard runningNovelID != nil, runningMode == .followingPlayback else { return }
        stop(reason: .stoppedAutomatically(reason))
    }

    private func finish(reason: StopReason, serial: Int,reportInLegacyLog:Bool) -> StopReason {
        commandLock.lock();defer{commandLock.unlock()}
        let wasManual = runningMode == .manual
        lock.lock()
        // 自分より後に始まった生成があるなら、その状態を消してはいけない。
        guard serial == runSerialUnsafe else {
            #if DEBUG
            print("[IrodoriFlow] autogen.finish stale=1 serial=\(serial) current=\(runSerialUnsafe) reason=\(reason)")
            #endif
            lock.unlock()
            // これが出たら、上に書いた「古い方が新しい方の状態を消す」状況が
            // 実際に起きているという事(直す前はここで消していた)。
            // 再現手順が分からなかったので、起きた事だけでも残す。
            AppInformationLogger.AddLog(message: "[VOICEVOX音声生成] 前の生成の後始末が遅れて届きました(状態は消していません)", isForDebug: true)
            return .stoppedAutomatically(NSLocalizedString("AfterAI_AudioSuperseded",value:"Another audio generation took over.",comment:""))
        }
        // run() は打ち切りを一律 .stoppedByUser として返してくるので、
        // stop() を呼んだ側が理由を申告していればそちらを優先する。
        var reason = reason
        if case .stoppedByUser = reason, let requested = requestedStopReasonUnsafe {
            reason = requested
        }
        requestedStopReasonUnsafe = nil
        runningNovelIDUnsafe = nil
        lockedIrodoriFill?.cancel()
        lockedIrodoriFill = nil
        boundedDialogueRevision=nil
        lastStopReasonUnsafe = reason
        #if DEBUG && !targetEnvironment(macCatalyst)
        print("[IrodoriFlow] autogen.finish t=\(Date().timeIntervalSince1970) stale=0 serial=\(serial) reason=\(reason) foreground=\(IrodoriRuntime.shared.canGenerate)")
        #endif
        lock.unlock()
        preparedPages.removeAll()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.runningNovelID == nil else { return }
            self.manualSettingTokens.removeAll()
        }
        if wasManual { setIdleTimerDisabled(false) }
        if reportInLegacyLog {
            AppInformationLogger.AddLog(message: "[VOICEVOX音声生成] \(reason.message)", isForDebug: true)
        }
        notifyProgressChanged()
        return reason
    }

    private func setIdleTimerDisabled(_ disabled: Bool) {
        DispatchQueue.main.async {
            AppIdleTimerCoordinator.shared.set(disabled,owner:"manual-audio-generation")
        }
    }

    private func notifyProgressChanged() {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Self.progressDidChangeNotification, object: nil)
        }
    }

    // MARK: - ロック中の再生追従
    struct LockedFillLead {
        private var currentPage: [(index: Int, seconds: Double)] = []
        private var laterPages = 0.0
        var seconds: Double { currentPage.reduce(laterPages) { $0 + $1.seconds } }
        mutating func dropThrough(_ index: Int) { currentPage.removeAll { $0.index <= index } }
        mutating func add(_ duration: Double, block: Int, onCurrentPage: Bool) {
            if onCurrentPage { currentPage.append((block, duration)) } else { laterPages += duration }
        }
    }

    /// Keeps only a small set of immutable page plans. Scope transitions also
    /// reset the generator's larger settings and loaded-story preparation.
    struct LockedFillPreparationMemo<Page> {
        private let byteLimit: Int
        private let pageLimit: Int
        private var epoch: UUID?
        private var pages: [(chapter: Int, page: Page, cost: Int)] = []
        init(byteLimit: Int = 2 * 1024 * 1024, pageLimit: Int = 4) {
            self.byteLimit = byteLimit
            self.pageLimit = pageLimit
        }
        mutating func begin(epoch: UUID) -> Bool {
            guard self.epoch != epoch else { return false }
            clear()
            self.epoch = epoch
            return true
        }
        mutating func clear() {
            epoch = nil
            pages.removeAll()
        }
        mutating func page(_ chapter: Int) -> Page? {
            guard let index = pages.firstIndex(where: { $0.chapter == chapter }) else { return nil }
            let hit = pages.remove(at: index)
            pages.append(hit)
            return hit.page
        }
        mutating func store(_ page: Page, chapter: Int, cost: Int) {
            guard pageLimit > 0, cost <= byteLimit else { return }
            pages.removeAll { $0.chapter == chapter }
            while !pages.isEmpty && (pages.count >= pageLimit || pages.reduce(0, { $0 + $1.cost }) > byteLimit - cost) {
                pages.removeFirst()
            }
            pages.append((chapter, page, cost))
        }
    }

    #if !targetEnvironment(macCatalyst)
    private struct LockedPreparationScope: Equatable {
        let novelID: String
        let playbackSession: VoicevoxSynthesisSession
        let routeRevision: UInt64
        let speechConfiguration: String
        let splitTargets: [String]
        let minimumSplitLength: Int
        let allowsOptionalFeatures: Bool
    }

    /// Realm observation lives on the main thread across the 15-second
    /// passes, not on a worker or inside a single generator task.
    private final class LockedPreparationObservation {
        let scope: LockedPreparationScope
        let realm: Realm
        var epoch = UUID()
        var tokens: [NotificationToken] = []
        var failed = false

        init(scope: LockedPreparationScope, realm: Realm) {
            self.scope = scope
            self.realm = realm
        }
    }

    @MainActor private var lockedPreparationObservation: LockedPreparationObservation?

    private func releaseLockedPreparationObservationWhenIdle() {
        DispatchQueue.main.async { [weak self] in
            guard let self, IrodoriRuntime.shared.canGenerate || !StorySpeaker.shared.isPlayng else { return }
            self.lockedPreparationObservation = nil
        }
    }

    @MainActor private func lockedPreparationTicket(_ fill: LockedIrodoriPlaybackFill, realm: Realm) -> (UUID, LockedPreparationScope) {
        let scope = LockedPreparationScope(novelID: fill.novelID, playbackSession: fill.session, routeRevision: fill.revision,
            speechConfiguration: IrodoriConfiguration.current.revision, splitTargets: VoicevoxCacheBlockSource.withMoreSplitTargets,
            minimumSplitLength: VoicevoxCacheBlockSource.moreSplitMinimumLetterCount,
            allowsOptionalFeatures: StorefrontFeaturePolicy.allowsOptionalFeatures)
        if let current = lockedPreparationObservation, current.scope == scope, current.realm == realm {
            // If this thread advances to a new version here, don't reuse a
            // snapshot while collection notifications are still catching up.
            if realm.refresh() { current.epoch = UUID() }
            return (current.failed ? UUID() : current.epoch, scope)
        }

        let observed = LockedPreparationObservation(scope: scope, realm: realm)
        lockedPreparationObservation = observed

        let changedOnMain: @MainActor (Bool, Bool) -> Void = { [weak self, weak observed] stopCurrentPass, failed in
            guard let self, let observed else { return }
            guard self.lockedPreparationObservation === observed else { return }
            observed.epoch = UUID()
            if failed { observed.failed = true }
            guard stopCurrentPass else { return }
            self.commandLock.lock(); defer { self.commandLock.unlock() }
            guard let fill = self.lockedIrodoriFill, fill.novelID == scope.novelID,
                  fill.session == scope.playbackSession, fill.revision == scope.routeRevision else { return }
            self.stop(reason: .stoppedAutomatically(NSLocalizedString("IrodoriL10n_Character_or_dialogue_assignments_changed", comment: "")))
        }

        // All these Realm observers are registered on the main thread
        // with no delivery queue, so Realm invokes them on that run loop.
        let changed: (Bool, Bool) -> Void = { stop, failed in
            MainActor.assumeIsolated { changedOnMain(stop, failed) }
        }

        func watch<T: Object>(_ results: Results<T>) -> NotificationToken {
            results.observe { change in
                // The first notification can include a write made since registration.
                switch change {
                case .initial: changed(false, false)
                case .update: changed(true, false)
                case .error: changed(true, true)
                }
            }
        }

        let novelID = scope.novelID
        observed.tokens = [
            watch(realm.objects(RealmSpeechModSetting.self)),
            watch(realm.objects(RealmSpeechWaitConfig.self)),
            watch(realm.objects(RealmSpeechSectionConfig.self)),
            watch(realm.objects(RealmSpeakerSetting.self)),
            watch(realm.objects(RealmStoryBulk.self).filter("novelID = %@", novelID)),
            watch(realm.objects(RealmManualDialoguePerson.self).filter("novelID = %@", novelID))
        ]
        if FixedChapterDialogueAssignments.available(realm) {
            observed.tokens.append(watch(realm.objects(RealmManualDialogueChapterAssignments.self).filter("novelID = %@", novelID)))
        }

        // Do not invalidate for reading-position writes to the novel or
        // unrelated global settings. Only these fields affect preparation.
        if let novel = RealmNovel.SearchNovelWith(realm: realm, novelID: novelID) {
            observed.tokens.append(novel.observe { (change: ObjectChange<RealmNovel>) in
                switch change {
                case .change(_, let fields):
                    if fields.contains(where: { ["defaultSpeakerID", "dialogueDetectionRuleRaw", "isDeleted"].contains($0.name) }) {
                        changed(true, false)
                    }
                case .deleted: changed(true, false)
                case .error: changed(true, true)
                }
            })
        } else { observed.failed = true }
        if let globals = RealmGlobalState.GetInstanceWith(realm: realm) {
            let relevant: Set<String> = ["defaultSpeakerID", "isSpeechWaitSettingUseExperimentalWait",
                "isEscapeAboutSpeechPositionDisplayBugOniOS12Enabled", "isOverrideRubyIsEnabled",
                "notRubyCharactorStringArray", "isIgnoreURIStringSpeechEnabled", "isDisableNarouRuby"]
            observed.tokens.append(globals.observe { (change: ObjectChange<RealmGlobalState>) in
                switch change {
                case .change(_, let fields):
                    if fields.contains(where: { relevant.contains($0.name) }) { changed(true, false) }
                case .deleted: changed(true, true)
                case .error: changed(true, true)
                }
            })
        } else { observed.failed = true }
        return (observed.epoch, scope)
    }


    #if DEBUG
    @MainActor static func lockedPreparationObserverForTesting() -> VoicevoxCacheGenerator { .init() }

    @MainActor func lockedPreparationEpochForTesting(_ fill: LockedIrodoriPlaybackFill, realm: Realm) -> UUID {
        lockedPreparationTicket(fill, realm: realm).0
    }
    #endif

    private func lockedPreparedPage(novelID: String, chapter: Int, epoch: UUID, scope: LockedPreparationScope,
                                   serial: Int) -> LockedPreparedPage? {
        pagePreparationLock.lock(); defer { pagePreparationLock.unlock() }
        guard !Task.isCancelled, ownsObserverRun(novelID: novelID, serial: serial) else { return nil }
        if lockedPageMemo.begin(epoch: epoch) { resetPagePreparation() }
        if let hit = lockedPageMemo.page(chapter) { return hit }
        guard let prepared = preparedPage(novelID: novelID, chapterNumber: chapter) else { return nil }
        let blocks = StoryTextClassifier.CategorizeStoryText(prepared: prepared, withMoreSplitTargets: scope.splitTargets,
            moreSplitMinimumLetterCount: scope.minimumSplitLength, allowsOptionalFeatures: scope.allowsOptionalFeatures)
        let result = LockedPreparedPage(story: prepared.story, blocks: blocks)
        let cost = prepared.story.content.utf8.count * 4 + blocks.reduce(0) {
            $0 + 160 + ($1.displayText.utf8.count + $1.speechText.utf8.count) * 4
        }
        lockedPageMemo.store(result, chapter: chapter, cost: cost)
        return result
    }

    private func runLockedIrodoriFill(_ fill: LockedIrodoriPlaybackFill, serial: Int) async -> StopReason {
        let core = VoicevoxCore.shared
        let modelUse = core.beginModelUse()
        defer { withExtendedLifetime(modelUse) {} }
        guard let end = Self.lastChapterNumber(novelID: fill.novelID), fill.chapterNumber <= end else { return .finished }
        guard setLastChapter(end, novelID: fill.novelID, serial: serial) else { return .stoppedByUser }
        let (preparationEpoch, scope) = await MainActor.run {
            RealmUtil.RealmBlock { self.lockedPreparationTicket(fill, realm: $0) }
        }
        var lead = LockedFillLead()
        for chapter in fill.chapterNumber...end {
            guard !Task.isCancelled, await core.lockedFillPlaybackIndex(fill) != nil else { return .stoppedByUser }
            let onCurrentPage = chapter == fill.chapterNumber
            // A missing page is a real hole; don't spend CPU past it.
            guard let prepared = lockedPreparedPage(novelID: fill.novelID, chapter: chapter,
                epoch: preparationEpoch, scope: scope, serial: serial) else { return Task.isCancelled ? .stoppedByUser : .finished }
            // Recompute these cheap keys from current model/voice and audio
            // cache identity; only the classified block plan is retained.
            let targets = VoicevoxCacheBlockSource.synthesisTargets(blocks: prepared.blocks, planningOnly: true)
            if onCurrentPage {
                guard !Task.isCancelled, let position = await core.lockedFillPlaybackIndex(fill) else { return .stoppedByUser }
                let passed = targets.count { $0.blockIndex < position }
                updateProgress(novelID: fill.novelID, story: prepared.story, generatedCount: passed,
                               totalCount: targets.count, expectedSerial: serial)
            }
            for target in targets {
                guard !Task.isCancelled, let position = await core.lockedFillPlaybackIndex(fill) else { return .stoppedByUser }
                lead.dropThrough(position)
                if VoicevoxCacheLead.keepGeneratingBelowSeconds <= lead.seconds { return .finished }
                if onCurrentPage && target.blockIndex <= position { continue }
                let isIrodori = target.styleId == IrodoriConfiguration.styleID
                if let duration = core.lockedFillCachedDuration(key: target.key, irodori: isIrodori,
                        novelID: fill.novelID, chapter: chapter, includeMemory: onCurrentPage) {
                    lead.add(duration, block: target.blockIndex, onCurrentPage: onCurrentPage)
                    continue
                }
                // Don't switch models for a different engine in a speculative CPU job,
                // and don't count future audio as continuous across an unfilled hole.
                guard isIrodori else { return .finished }
                if let cause = Self.currentStopCause() { return .limitReached(cause) }
                await waitWhilePaused(novelID: fill.novelID, story: prepared.story,
                                      generatedCount: target.blockIndex, totalCount: targets.count)
                guard !Task.isCancelled, let live = await core.lockedFillPlaybackIndex(fill) else { return .stoppedByUser }
                if onCurrentPage && target.blockIndex <= live { continue }
                do {
                    // Await one result including the disk write. The same queue gives
                    // demand and current-page prefetch priority over this one fill.
                    let duration = try await core.synthesizeLockedIrodoriFill(text: target.text,
                        voiceIdentifier: target.voiceIdentifier, chapterNumber: chapter, fill: fill)
                    lead.add(duration, block: target.blockIndex, onCurrentPage: onCurrentPage)
                } catch is CancellationError { return .stoppedByUser }
                catch is BufferedSpeculationDeferred { return .stoppedByUser }
                catch { return .failed(error.localizedDescription) }
            }
        }
        return .finished
    }
    #endif

    // MARK: - 本体

    private func run(novelID: String, session: VoicevoxSynthesisSession, throughChapter:Int?,serial:Int,stats:inout AfterAIStats,report:(@MainActor (AfterAIEvent)->Void)?) async -> StopReason {
        // 文章間・章間・一時待機も同じ生成バッチ。stop要求後も実処理が抜けるまで返却しない。
        let modelUse = VoicevoxCore.shared.beginModelUse()
        defer { withExtendedLifetime(modelUse) {} }
        // Only a live automatic fill has a playback ID. Manual generation
        // continues to start from the saved reading position.
        let followsLivePlayback = session.playbackID != nil
        let liveStart = followsLivePlayback ? await liveFillPosition(novelID: novelID, session: session) : nil
        if followsLivePlayback && liveStart == nil { return .stoppedByUser }
        guard let start = Self.fillStartPosition(saved: startPosition(novelID: novelID, throughChapter: throughChapter),
                                                 live: liveStart) else {
            return .failed("読み込む話が見つかりません")
        }
        guard let bookLastChapter = Self.lastChapterNumber(novelID: novelID) else {
            return .failed("話数が分かりません")
        }
        let lastChapterNumber=min(bookLastChapter,throughChapter ?? bookLastChapter)
        guard start.chapterNumber<=lastChapterNumber else{return .finished}
        guard setLastChapter(lastChapterNumber, novelID: novelID, serial: serial) else { return .stoppedByUser }

        var chapterNumber = start.chapterNumber
        var blockIndex = start.blockIndex
        var needsInitialProgress = true

        while chapterNumber <= lastChapterNumber {
            if Task.isCancelled { return .stoppedByUser }
            if let cause = Self.currentStopCause() { return .limitReached(cause) }

            let currentChapter=chapterNumber
            func reportPage(processed:Int,eligible:Int) async {
                if let report {
                    await report(.chapter(.init(chapter:currentChapter,lastChapter:lastChapterNumber,processed:processed,eligible:eligible)))
                }
            }
            await reportPage(processed:0,eligible:0)
            guard let prepared = preparedPage(novelID: novelID, chapterNumber: chapterNumber) else {
                stats.unavailablePages += 1
                // 未ダウンロードの話などは飛ばす(あとから落とされたら次回作られる)。
                chapterNumber += 1
                blockIndex = 0
                continue
            }

            let story = prepared.story
            let bookmark = throughChapter != nil && chapterNumber==start.chapterNumber
                ? (blockIndex: start.blockIndex, displayOffset: start.displayOffset) : nil
            let targets = VoicevoxCacheBlockSource.synthesisTargets(prepared:prepared,
                requiresReadyDialogue:throughChapter != nil,bookmark:bookmark)
            var generatedCount = targets.filter { $0.blockIndex < blockIndex }.count
            if needsInitialProgress || throughChapter != nil {
                updateProgress(novelID: novelID, story: story, generatedCount: generatedCount,
                               totalCount: targets.count, expectedSerial: serial)
                needsInitialProgress = false
            }

            let failuresBeforePage=stats.failed
            let eligibleTargets=targets.filter {$0.blockIndex>=blockIndex}
            var processed=0
            #if DEBUG
            let trackGPUFill = throughChapter == nil && runningMode == .followingPlayback
                && !VoicevoxDiskCacheStore.usesIrodoriCPUInForeground
                && eligibleTargets.contains { $0.styleId == IrodoriConfiguration.styleID }
            func traceGPUFill(_ outcome: String, block: Int) {
                guard trackGPUFill else { return }
                IrodoriPlaybackMetrics.record(style: IrodoriConfiguration.styleID, values: [
                    "event": "foreground_gpu_fill", "outcome": outcome, "block_index": block,
                    "page_offset": currentChapter - start.chapterNumber])
            }
            traceGPUFill("page_entered", block: blockIndex)
            #endif
            for target in eligibleTargets {
                if Task.isCancelled { return .stoppedByUser }
                await waitWhilePaused(novelID: novelID, story: story, generatedCount: generatedCount, totalCount: targets.count)
                if Task.isCancelled { return .stoppedByUser }
                if followsLivePlayback {
                    guard let live = await liveFillPosition(novelID: novelID, session: session) else { return .stoppedByUser }
                    if Self.fillTargetAlreadyReached(chapter: chapterNumber, block: target.blockIndex, live: live) { continue }
                }

                if VoicevoxDiskCacheStore.shared.contains(novelID: novelID, chapterNumber: chapterNumber, key: target.key) {
                    // 既にある物を合成し直しはしないが、それが一時分だった場合は
                    // 作らせた分へ移しておく(移さないと「作成済み」に数えられず、
                    // 後で一時分の刈り取りに消されて、作ったはずの所に穴が空く)。
                    if runningMode == .manual {
                        VoicevoxDiskCacheStore.shared.promoteToPermanent(
                            novelID: novelID, chapterNumber: chapterNumber, key: target.key)
                    }
                    stats.cached += 1
                    generatedCount += 1
                    processed += 1
                    await reportPage(processed:processed,eligible:eligibleTargets.count)
                    continue
                }
                if let cause = Self.currentStopCause() { return .limitReached(cause) }

                do {
                    // 合成そのものは、再生側と共通の一本の待ち行列に頼む(優先度は最も低い)。
                    // 同じブロックを先行合成や再生側が作りかけていれば、その完成に相乗りする
                    // ので、二度手間は起きない。出来た物は行列のワーカーが指定の置き場所
                    // (「作って」と言われた分だけ作成済み、それ以外は一時分)へ置き終えてから
                    // 戻ってくる。ここで自分で合成も保存もしないので、
                    // 「作り終えたのに、まだ見えない」隙も生まれない。
                    try await VoicevoxCore.shared.synthesizeForBackgroundFill(
                        text: target.text, styleId: target.styleId, voiceIdentifier: target.voiceIdentifier,
                        novelID: novelID, chapterNumber: chapterNumber,
                        isPermanent: runningMode == .manual, session: session, blockIndex: target.blockIndex,
                        requiresDiskCommit:throughChapter != nil)
                    stats.created += 1
                } catch is BufferedSpeculationDeferred {
                    if followsLivePlayback {
                        guard let live = await liveFillPosition(novelID: novelID, session: session) else { return .stoppedByUser }
                        // Playback can overtake this request while it waits for
                        // the model. Skip past it instead of ending the fill.
                        if Self.fillTargetAlreadyReached(chapter: chapterNumber, block: target.blockIndex, live: live) {
                            #if DEBUG
                            traceGPUFill("playback_overtook_target", block: target.blockIndex)
                            #endif
                            continue
                        }
                    }
                    #if DEBUG
                    traceGPUFill("yielded_to_playback", block: target.blockIndex)
                    #endif
                    return .stoppedAutomatically(NSLocalizedString("AfterAI_AudioPlaybackPriority", comment: ""))
                } catch is CancellationError {
                    #if DEBUG
                    traceGPUFill("cancelled", block: target.blockIndex)
                    #endif
                    return .stoppedByUser
                } catch {
                    // 1ブロックの失敗で全体を止めない(記号だけのブロック等で形態素解析に
                    // 失敗する事がある)。数十分かけた生成が1件で止まる方が困る。
                    stats.failed += 1
                    if case .styleNotFound = error as? VoicevoxCoreError {stats.missingModelCount += 1}
                    AppInformationLogger.AddLog(message: "[VOICEVOX音声生成] 1ブロックの生成に失敗(飛ばします): \(error.localizedDescription)", isForDebug: true)
                }

                generatedCount += 1
                processed += 1
                await reportPage(processed:processed,eligible:eligibleTargets.count)
                updateProgress(novelID: novelID, story: story, generatedCount: generatedCount, totalCount: targets.count)
            }

            if !eligibleTargets.isEmpty,stats.failed==failuresBeforePage {stats.lastPreparedChapter=chapterNumber}
            chapterNumber += 1
            blockIndex = 0
        }
        if Task.isCancelled {return .stoppedByUser}
        return .finished
    }

    /// 生成を進めてよくなるまで待つ。止めるのではなく待つのは、
    /// 「数十分かけて作っている途中で勝手に終わっていた」方が困るため
    /// (待っている間は理由を進捗に出すので、止まって見えても不安にならない)。
    ///
    ///  - 背面にいる間: 「起動しっぱなしで放置」させる機能なので、背面に落ちた
    ///    = 利用者が別の事を始めた、という事。そのまま作り続けると電池を焼くし、
    ///    背面のCPU上限でスレッド数が1に絞られて何倍も遅くなる。
    ///  - 小説の更新確認(ダウンロード)中: 更新確認自体がかなり重い処理で、
    ///    同時に走らせると両方が遅くなる。生成は急ぐ物ではないので譲る。
    ///    利用者が明示的に始めた生成を勝手に終わらせはせず、確認が終われば自分で再開する。
    func waitWhilePaused(novelID: String, story: Story, generatedCount: Int, totalCount: Int,
                         downloadActivity: () -> Bool = { NovelDownloadQueue.shared.hasDownloadWork },
                         pauseSleep: () async throws -> Void = { try await Task.sleep(nanoseconds: 2_000_000_000) }) async {
        var didPause = false
        // 読み上げに追従した自動生成は、背面でこそ効かせたい
        //(背面バッテリー再生こそが、キャッシュが無いと無音だらけになる状況そのもの)。
        // CPU の使い過ぎは CPUガバナーとスレッド数の自動切り替えが抑えるので、
        // ここで止める必要は無い。
        let pausesInBackground = (runningMode == .manual)
        while true {
            if Task.isCancelled { return }
            let isBackground = pausesInBackground && VoicevoxPrefetchThrottleMonitor.shared.isBackground
            let isDownloading = downloadActivity()
            if isBackground == false && isDownloading == false { break }
            updateProgress(novelID: novelID, story: story, generatedCount: generatedCount, totalCount: totalCount,
                           isPausedByBackground: isBackground, isPausedByDownload: isBackground == false && isDownloading)
            didPause = true
            try? await pauseSleep()
        }
        if didPause {
            updateProgress(novelID: novelID, story: story, generatedCount: generatedCount, totalCount: totalCount)
        }
    }

    private func setLastChapter(_ chapter: Int, novelID: String, serial: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard serial == runSerialUnsafe, runningNovelIDUnsafe == novelID, !Task.isCancelled else { return false }
        lastChapterNumberUnsafe = chapter
        return true
    }

    private func updateProgress(novelID: String, story: Story, generatedCount: Int, totalCount: Int,
                                isPausedByBackground: Bool = false, isPausedByDownload: Bool = false,
                                expectedSerial: Int? = nil) {
        let summary = VoicevoxDiskCacheStore.shared.summary(novelID: novelID)
        let generatedChapterCount = VoicevoxDiskCacheStore.shared.chapterNumbers(novelID: novelID).count
        lock.lock()
        let lastChapterNumber = lastChapterNumberUnsafe
        lock.unlock()
        let progress = VoicevoxCacheGenerationProgress(
            chapterNumber: story.chapterNumber,
            chapterTitle: story.subtitle,
            generatedBlockCount: generatedCount,
            totalBlockCount: totalCount,
            totalAudioSeconds: summary.audioSeconds,
            lastChapterNumber: lastChapterNumber,
            generatedChapterCount: generatedChapterCount,
            isPausedByBackground: isPausedByBackground,
            isPausedByDownload: isPausedByDownload
        )
        lock.lock()
        if let expectedSerial, expectedSerial != runSerialUnsafe || runningNovelIDUnsafe != novelID || Task.isCancelled {
            lock.unlock()
            return
        }
        progressUnsafe = progress
        lock.unlock()
        notifyProgressChanged()
    }

    // MARK: - 開始位置

    /// **常に「今の読み上げ位置」から**始める。前回の続きからではない。
    ///
    /// 前回の到達点から再開すると、読み上げ位置を前に戻してから生成を始めた時に
    /// 「読んでいる所ではなく、ずっと先の続きが作られる」事になり、期待と食い違う。
    /// 既に作ってある分は `contains` で即座に飛ばせる(音声を読まずに判定できる)ので、
    /// 作成済みの範囲を通り抜けるコストはページの分割処理だけで済む。
    /// これで「読んでいる所から先を埋める」という一貫した意味になり、
    /// 「どこから作ったか」を覚えておく必要も無くなる。
    struct StartPosition: Equatable, Sendable {
        let chapterNumber:Int
        let blockIndex:Int
        var displayOffset:Int=0
    }

    static func fillStartPosition(saved: @autoclosure () -> StartPosition?, live: StartPosition?) -> StartPosition? {
        live ?? saved()
    }

    static func fillTargetAlreadyReached(chapter: Int, block: Int, live: StartPosition?) -> Bool {
        guard let live else { return false }
        return chapter < live.chapterNumber || (chapter == live.chapterNumber && block <= live.blockIndex)
    }

    @MainActor
    private func liveFillPosition(novelID: String, session: VoicevoxSynthesisSession) -> StartPosition? {
        let core = VoicevoxCore.shared
        let book = StorySpeaker.shared
        let speaker = book.speaker
        let block = speaker.currentSpeechBlockIndex
        guard !Task.isCancelled, book.isPlayng,
              speaker.speaker.voicevoxSynthesisSession == session,
              core.isSynthesisSessionCurrent(session),
              let context = core.diskCacheContext, context.novelID == novelID,
              book.storyID == RealmStoryBulk.CreateUniqueID(novelID: novelID, chapterNumber: context.chapterNumber),
              block >= 0 else { return nil }
        return .init(chapterNumber: context.chapterNumber, blockIndex: block)
    }
    private func startPosition(novelID: String, throughChapter:Int?) -> StartPosition? {
        return RealmUtil.RealmBlock { (realm) -> StartPosition? in
            guard let novel = RealmNovel.SearchNovelWith(realm: realm, novelID: novelID) else { return nil }
            let chapterNumber = novel.readingChapterNumber ?? 1
            if let throughChapter,chapterNumber>throughChapter {
                return .init(chapterNumber:chapterNumber,blockIndex:0)
            }
            guard let story = RealmStoryBulk.SearchStoryWith(realm: realm, novelID: novelID, chapterNumber: chapterNumber) else {
                return StartPosition(chapterNumber:chapterNumber,blockIndex:0)
            }
            // 読んでいる途中なら、その位置を含むブロックから作る。
            // 手前を作っても聴き直さないなら無駄になるため。
            let readLocation = story.readLocation(realm: realm)
            guard readLocation>0,let prepared=preparedPage(novelID:novelID,chapterNumber:chapterNumber) else {
                return StartPosition(chapterNumber:chapterNumber,blockIndex:0)
            }
            let blocks=VoicevoxCacheBlockSource.blocks(prepared:prepared)
            let bookmark=Self.locateBookmark(in:blocks,displayLocation:readLocation)
            return StartPosition(chapterNumber:chapterNumber,
                blockIndex:bookmark?.blockIndex ?? (throughChapter == nil ? 0 : blocks.count),
                displayOffset:throughChapter == nil ? 0 : bookmark?.displayOffset ?? 0)
        }
    }

    /// SpeechBlockSpeaker.SetSpeechLocation() と同じ手順で、表示位置からブロック番号を求める。
    static func locateBookmark(in blocks:[CombinedSpeechBlock],displayLocation:Int)->(blockIndex:Int,displayOffset:Int)? {
        var remaining=max(0,displayLocation)
        for (index,block) in blocks.enumerated() {
            let length=block.displayText.unicodeScalars.count
            if remaining>=length {remaining-=length;continue}
            return (index,remaining)
        }
        return nil
    }

    // MARK: - Realm / ディスク

    /// 本文を塊(bulk)単位で先読みしておくための入れ物。
    ///
    /// 本文は100ページ単位で zip + JSON に固めて保存されており、1ページ読むだけでも
    /// その塊を丸ごと展開し直す(実測で1ページあたり約0.28秒)。ページを順に舐める
    /// この処理では、既に作ってあるページを飛ばすだけでもその展開が毎回走ってしまい、
    /// 1000ページの作り直しでは展開だけで5分近くを捨てる事になる。
    /// 塊ごとに1回だけ読んで持っておく。
    private var loadedStories: [Int: Story] = [:]
    private var loadedStoriesNovelID: String?

    /// 読み上げ設定。小説の中では変わらないのに、組み立てには Realm から
    /// 5000件超の読み替え辞書を読む必要があり1回で数百ミリ秒かかる。
    /// ページごとにやり直すと、ページ数に比例して無駄に重くなる。
    private let pagePreparationLock = NSRecursiveLock()
    private let preparedPages = ManualDialoguePreparedPageCache()
    private struct LockedPreparedPage { let story: Story; let blocks: [CombinedSpeechBlock] }
    private var lockedPageMemo = LockedFillPreparationMemo<LockedPreparedPage>()
    private var loadedStoriesRevision = UUID()
    private var manualSettingTokens: [NotificationToken] = []
    private var speechSettings: StoryTextClassifier.StorySpeechSettings?
    private var speechSettingsNovelID: String?
    private var speakerCache = StoryTextClassifier.SpeakerSettingCache()

    // Caller owns pagePreparationLock.
    private func resetPagePreparation() {
        preparedPages.removeAll()
        loadedStoriesRevision = UUID()
        speechSettings = nil
        speechSettingsNovelID = nil
        speakerCache = StoryTextClassifier.SpeakerSettingCache()
        loadedStories.removeAll()
        loadedStoriesNovelID = nil
    }

    private func preparedPage(novelID: String, chapterNumber: Int) -> StoryTextClassifier.PreparedStorySpeech? {
        pagePreparationLock.lock(); defer { pagePreparationLock.unlock() }
        guard let story = story(novelID: novelID, chapterNumber: chapterNumber) else { return nil }
        return preparedPages.prepare(story: story, settings: settings(novelID: novelID), sourceRevision: loadedStoriesRevision)
    }

    /// A StorySpeaker observer can deliver the last AI write after the
    /// one-shot job starts. It is safe only if the current playback inputs
    /// still match the revision captured at handoff. Later edits still stop it.
    func stopForDialogueChange(novelID:String) {
        commandLock.lock();defer{commandLock.unlock()}
        guard runningNovelID==novelID else{return}
        if let revision=boundedDialogueRevision,
           !RealmUtil.RealmBlock(block:{revision.hasChanged(realm:$0,novelID:novelID)}) {return}
        stop(reason:.stoppedAutomatically(NSLocalizedString("IrodoriL10n_Character_or_dialogue_assignments_changed", comment: "")))
    }

    private func ownsObserverRun(novelID:String,serial:Int)->Bool {
        lock.lock();defer{lock.unlock()}
        return runningNovelIDUnsafe==novelID && runSerialUnsafe==serial
    }

    private func observeManualSettings(novelID:String,serial:Int) {
        DispatchQueue.main.async { [weak self] in
            guard let self,self.ownsObserverRun(novelID:novelID,serial:serial) else{return}
            func changed(dialogueOnly:Bool=false) {
                self.commandLock.lock();defer{self.commandLock.unlock()}
                guard self.ownsObserverRun(novelID:novelID,serial:serial) else{return}
                if dialogueOnly {self.stopForDialogueChange(novelID:novelID)}
                else {self.stop(reason: .stoppedAutomatically(NSLocalizedString("IrodoriL10n_Character_or_dialogue_assignments_changed", comment: "")))}
            }
            RealmUtil.RealmBlock { realm in
                self.manualSettingTokens = [
                    DialogueRuleStore.observe(realm: realm, novelID: novelID) { changed(dialogueOnly:true) },
                    realm.objects(RealmSpeakerSetting.self).observe { change in if case .update = change { changed() } },
                    realm.objects(RealmSpeechSectionConfig.self).observe { change in if case .update = change { changed() } },
                    realm.objects(RealmStoryBulk.self).filter("novelID = %@", novelID).observe { change in if case .update = change { changed() } }
                ] + ManualDialoguePlaybackObservation.observe(realm:realm,novelID:novelID){changed(dialogueOnly:true)}
            }
        }
    }

    private func settings(novelID: String) -> StoryTextClassifier.StorySpeechSettings {
        if speechSettingsNovelID == novelID, let settings = speechSettings { return settings }
        let speakerCache = self.speakerCache
        let settings = RealmUtil.RealmBlock { realm in
            return StoryTextClassifier.GatherStorySpeechSettings(realm: realm, novelID: novelID, speakerCache: speakerCache)
        }
        speechSettings = settings
        speechSettingsNovelID = novelID
        return settings
    }

    private func story(novelID: String, chapterNumber: Int) -> Story? {
        if loadedStoriesNovelID == novelID, let story = loadedStories[chapterNumber] {
            return story
        }
        // その塊(100ページ)ぶんをまとめて読む。
        let bulkFirstChapter = ((chapterNumber - 1) / RealmStoryBulk.bulkCount) * RealmStoryBulk.bulkCount + 1
        let chapterNumbers = Array(bulkFirstChapter..<(bulkFirstChapter + RealmStoryBulk.bulkCount))
        loadedStoriesRevision = UUID()
        preparedPages.removeAll()
        loadedStories = VoicevoxCacheBlockSource.stories(novelID: novelID, chapterNumbers: chapterNumbers)
        loadedStoriesNovelID = novelID
        return loadedStories[chapterNumber]
    }

    private static func lastChapterNumber(novelID: String) -> Int? {
        return RealmUtil.RealmBlock { (realm) -> Int? in
            return RealmNovel.SearchNovelWith(realm: realm, novelID: novelID)?.lastChapterNumber
        }
    }

    /// 今これ以上作ってよいか(駄目ならその理由)。
    /// 容量の合計は毎回ディレクトリを読み直すのではなく、保存層が持っている
    /// 一覧から求まるので、ブロックごとに呼んでも重くない。
    static func currentStopCause() -> VoicevoxCacheLimits.StopCause? {
        return VoicevoxCacheLimits.stopCause(
            usedBytes: Int64(VoicevoxDiskCacheStore.shared.totalSummary().byteCount),
            freeBytes: freeBytes()
        )
    }

    static func freeBytes() -> Int64? {
        let url = URL(fileURLWithPath: NSHomeDirectory())
        guard let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]) else { return nil }
        return values.volumeAvailableCapacityForImportantUsage
    }
}

/// The UI waits for the return to the originating screen; the actual audio
/// job never waits for an acknowledgement. The generator callback retains this presenter
/// until a result is recorded, even if the originating screen has gone away.
@MainActor final class PostAnalysisAudioNotice {
    private var chapter:VoicevoxCacheGenerator.AfterAIPageProgress?
    private var result:(title:String,detail:String)?
    private var wantsProgress=true
    private var allowed=false
    private var retryScheduled=false
    private var attempts=0
    private weak var progress:UIAlertController?
    private let presenter:()->UIViewController?

    init(presenter:@escaping ()->UIViewController?) {self.presenter=presenter}

    func receive(_ event:VoicevoxCacheGenerator.AfterAIEvent) {
        switch event {
        case .chapter(let page):
            chapter=page
        case .terminal(let title,let detail):
            guard result==nil else{return}
            result=(title,detail)
            attempts=0
            AppInformationLogger.AddLogWithStruct(message:title+"\n"+detail,isForDebug:false,category:"post-analysis-audio")
        }
        render()
    }

    func allowPresentation() {allowed=true;attempts=0;render()}

    private func render() {
        guard allowed else{return}
        if result != nil,let progress,progress.presentingViewController != nil,!progress.isBeingDismissed {
            self.progress=nil
            progress.dismiss(animated:true) { self.render() }
            return
        }
        guard result != nil || (wantsProgress && chapter != nil) else{return}
        guard let visible=presenter(),visible.viewIfLoaded?.window != nil,
              UIApplication.shared.applicationState == .active else{retry();return}
        if let progress,visible.presentedViewController === progress,let chapter {
            progress.message=chapter.message
            return
        }
        guard visible.presentedViewController==nil,visible.transitionCoordinator==nil,
              !visible.isBeingDismissed,!visible.isMovingFromParent else{retry();return}
        if let result {
            // Keep the durable notice even if presentation is no longer possible.
            self.result=nil
            allowed=false
            let alert=UIAlertController(title:result.title,message:result.detail,preferredStyle:.alert)
            alert.addAction(UIAlertAction(title:NSLocalizedString("AfterAI_AudioOK",value:"OK",comment:""),style:.default))
            visible.present(alert,animated:true)
        } else if let chapter {
            let alert=UIAlertController(title:NSLocalizedString("AfterAI_AudioWorking",value:"Preparing audio…",comment:""),
                                        message:chapter.message,preferredStyle:.alert)
            alert.addAction(UIAlertAction(title:NSLocalizedString("AfterAI_AudioOK",value:"OK",comment:""),style:.default) {[weak self] _ in
                self?.wantsProgress=false
                self?.progress=nil
            })
            progress=alert
            visible.present(alert,animated:true)
        }
    }
    private func retry() {
        guard !retryScheduled,attempts<20 else{return}
        retryScheduled=true
        attempts += 1
        DispatchQueue.main.asyncAfter(deadline:.now()+0.15) {
            self.retryScheduled=false
            self.render()
        }
    }
}
#endif
