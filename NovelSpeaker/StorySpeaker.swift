//
//  StorySpeaker.swift
//  NovelSpeaker
//
//  Created by 飯村卓司 on 2019/05/19.
//  Copyright © 2019 IIMURA Takuji. All rights reserved.
//

import UIKit
import RealmSwift
import MediaPlayer
import IceCream

protocol StorySpeakerDeletgate {
    func storySpeakerStartSpeechEvent(storyID:String)
    func storySpeakerStopSpeechEvent(storyID:String)
    func storySpeakerUpdateReadingPoint(storyID:String, range:NSRange)
    func storySpeakerStoryChanged(story:Story)
}

class AnnounceSpeaker : SpeakRangeDelegate {
    let speaker = Speaker()
    var handler:(()->Void)? = nil
    var isWillSpeakRangeCalled:Bool = false
    #if DEBUG && targetEnvironment(simulator)
    var startForTesting: ((String) -> Void)?
    #endif
    
    init() {
        speaker.delegate = self
    }
    
    func willSpeakRange(range:NSRange) { isWillSpeakRangeCalled = true }
    func finishSpeak(isCancel: Bool, speechString: String) {
        if isCancel == false {
            self.handler?()
        }
    }
    
    func SetVoiceSettings(voiceIdentifier:String, language:String, pitch:Float, rate:Float, volume:Float) {
        speaker.SetVoiceWith(identifier: voiceIdentifier, language: language)
        speaker.pitch = pitch
        speaker.rate = rate
        speaker.volume = volume
        speaker.Speech(text: " ")
    }
    
    func StartAnnounce(text:String, completion: (()->Void)?) {
        // 発音すべき文字が無い(空、または改行・空白のみ)テキストを AVSpeechSynthesizer に
        // 渡すと、端末によってはコールバックを一切返さず synth が固着し、この後ろの
        // completion 連鎖(章送り後の次章再生開始など)がストールする。
        // その場合は喋らせず、即 completion を呼んで連鎖を継続させる。
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            self.handler = nil
            completion?()
            return
        }
        self.handler = completion
        isWillSpeakRangeCalled = false
        #if DEBUG && targetEnvironment(simulator)
        if let startForTesting { startForTesting(text); return }
        #endif
        if speaker.isSpeaking() {
            speaker.Stop()
        }
        speaker.Speech(text: text)
    }
    func StopAnnounce() {
        self.handler = nil
        if speaker.isSpeaking() {
            speaker.Stop()
        }
    }
}

struct IrodoriExhaustionAnnouncementState {
    private(set) var generation = 0
    private var lastEventID: UUID?
    mutating func invalidate() { generation &+= 1 }
    mutating func accept(eventID: UUID) -> Int? {
        guard lastEventID != eventID else { return nil }
        lastEventID = eventID
        return generation
    }
    func isCurrent(_ token: Int) -> Bool { token == generation }
}

class StorySpeaker: NSObject, SpeakRangeDelegate, RealmObserverResetDelegate {
    public static let shared = StorySpeaker()
    
    let speaker = SpeechBlockSpeaker()
    let announceSpeaker = AnnounceSpeaker()
    private var exhaustionAnnouncement = IrodoriExhaustionAnnouncementState()
    let dummySoundLooper = DummySoundLooper()
    let pageTurningSoundPlayer = DuplicateSoundPlayer()
    var delegateArray = NSHashTable<AnyObject>.weakObjects()

    var storyID:String = ""
    var globalStateObserverToken:NotificationToken? = nil
    var storyObserverToken:NotificationToken? = nil
    var storyObserverStoryID:String = ""
    var storyObserverStoryBulkID:String = ""
    var defaultSpeakerSettingObserverToken:NotificationToken? = nil
    var speechSectionConfigArrayObserverToken:NotificationToken? = nil
    var manualDialogueObserverTokens: [NotificationToken] = []
    var speechModSettingArrayObserverToken:NotificationToken? = nil
    var bookmarkObserverToken:NotificationToken? = nil
    var speakerSettingObserverToken:NotificationToken? = nil
    var speechWaitSettingNotificationToken:NotificationToken? = nil
    var bookmarkObserverNovelID:String = ""
    var maxSpeechInSecTimer:Timer? = nil
    var isMaxSpeechTimeExceeded = false
    var isNeedApplySpeechConfigs = true
    
    // SpeechBlockSpeaker 内部で分割されているblockの大きさを制御する値なのだけれど、
    // 残念なことに StorySpeaker は次の Story を自動で読み込んで SpeechBlockSpeakr に渡す事をするため、
    // この制御値を保存しておく必要があります。
    var withMoreSplitTargets:[String] = ["。", "、", "　", "\n"]
    var moreSplitMinimumLetterCount:Int = 200 //Int.max
    
    var targetFolderNameForGoToNextSelectedFolderdNovel:String? = nil
    var updateDateWithoutNotifyingTokens:[NotificationToken?] = []

    private override init() {
        super.init()
        // Speaker(発話の最下層)に、発話直前のオーディオセッション準備役として自分を登録する。
        // これにより Speaker は StorySpeaker を直接参照せず、依存を逆転させている。
        Speaker.audioSessionCoordinator = self
        #if false // AVSpeechSynthesizer を開放するとメモリ解放できそうなので必要なくなりました
        UpdateMoreSplitMinimumLetterCount()
        #endif
        EnableMPRemoteCommandCenterEvents()
        speaker.delegate = self
        audioSessionInit(isActive: false)
        observeGlobalState()
        observeSpeakerSetting()
        observeSpeechModSetting()
        observeSpeechWaitSetting()
        dummySoundLooper.setMediaFile(forResource: "Silent3sec", ofType: "mp3")
        registerAudioNotifications()
        if !pageTurningSoundPlayer.setMediaFile(forResource: "nc48625", ofType: "m4a", maxDuplicateCount: 1) {
            print("pageTurningSoundPlayer load media failed.")
        }
        ApplyDefaultSpeakerSettingToAnnounceSpeaker()
        RealmObserverHandler.shared.AddDelegate(delegate: self)
    }
    
    deinit {
        RealmObserverHandler.shared.RemoveDelegate(delegate: self)
        DisableMPRemoteCommandCenterEvents()
        unregistAudioNotifications()
    }
    
    #if false // AVSpeechSynthesizer を開放するとメモリ解放できそうなので必要なくなりました
    public func UpdateMoreSplitMinimumLetterCount() {
        let moreSplitTargetsMinimumCount = NovelSpeakerUtility.GetMoreSplitTargetsMinimumCount()
        if NovelSpeakerUtility.GetIsDisableWillSpeakRange() && moreSplitTargetsMinimumCount <= 10000 {
            // willSpeakRange が呼ばれない場合、読み上げが終了するまでは読み上げ位置が更新されないため、
            // 強引に withMoreSplitTargets の文字で区切らせて、最小 moreSplitMinimumLetterCount の長さの単位までで区切らせて
            // その区切りで発話をやり直させる事で読み上げ位置を強引に更新させます。
            // ただ、発話が止まってから再開する時に一旦空白が開くので
            // moreSplitMinimumLetterCount を小さい値にしてしまうとぶつ切れしてしまうので
            // そこそこの長さに設定します。
            // ……まぁアレです。地味にぶつ切れになるけれど我慢しておくんなまし(´・ω・`)
            self.moreSplitMinimumLetterCount = moreSplitTargetsMinimumCount
            self.withMoreSplitTargets = ["。", "、", ".", " ", "　", "\n"]
        }else{
            self.moreSplitMinimumLetterCount = Int.max
            self.withMoreSplitTargets = []
        }
    }
    #endif // AVSpeechSynthesizer を開放するとメモリ解放できそうなので必要なくなりました
    
    func StopObservers() {
        globalStateObserverToken = nil
        storyObserverToken = nil
        defaultSpeakerSettingObserverToken = nil
        speechSectionConfigArrayObserverToken = nil
        manualDialogueObserverTokens.removeAll()
        prevObserveSpeechConfigNovelID = ""
        speechModSettingArrayObserverToken = nil
        bookmarkObserverToken = nil
        speakerSettingObserverToken = nil
        speechWaitSettingNotificationToken = nil
    }
    func RestartObservers() {
        StopObservers()
        let novelID = RealmStoryBulk.StoryIDToNovelID(storyID: storyID)
        observeGlobalState()
        observeSpeechConfig(novelID: novelID)
        observeBookmark(novelID: novelID)
        observeStory(storyID: storyID)
        observeSpeakerSetting()
        observeSpeechModSetting()
        observeSpeechWaitSetting()
    }
    
    private struct DefaultSpeakerSelection: Equatable {
        let novelID: String
        let novelSpeakerID: String?
        let globalSpeakerID: String?
    }
    private let preparedDefaultSpeakerSelectionLock = NSLock()
    private var preparedDefaultSpeakerSelection: DefaultSpeakerSelection?

    private func defaultSpeakerSelection(realm: Realm, novelID: String) -> DefaultSpeakerSelection {
        DefaultSpeakerSelection(novelID: novelID,
            novelSpeakerID: RealmNovel.SearchNovelWith(realm: realm, novelID: novelID)?.defaultSpeakerID,
            globalSpeakerID: RealmGlobalState.GetInstanceWith(realm: realm)?.defaultSpeakerID)
    }

    func ApplyStoryToSpeaker(story:Story, withMoreSplitTargets:[String], moreSplitMinimumLetterCount:Int, readLocation:Int) {
        // Remember the selected IDs before preparing speech. Changing a novel's
        // selection does not write to the speaker object observed elsewhere.
        let selection = RealmUtil.RealmBlock { defaultSpeakerSelection(realm: $0, novelID: story.novelID) }
        speaker.SetStory(story: story, withMoreSplitTargets:withMoreSplitTargets, moreSplitMinimumLetterCount:moreSplitMinimumLetterCount)
        preparedDefaultSpeakerSelectionLock.lock()
        preparedDefaultSpeakerSelection = selection
        preparedDefaultSpeakerSelectionLock.unlock()
        // VOICEVOX の音声ディスクキャッシュは小説ごと・話ごとに置いてあるが、
        // VoicevoxCore からは今どこを読んでいるか分からないので、ここで教える。
        VoicevoxCore.shared.setDiskCacheContext(novelID: story.novelID, chapterNumber: story.chapterNumber)
        recordBakedDefaultSpeakerConfig()
        observeSpeechConfig(novelID: story.novelID)
        speaker.SetSpeechLocation(location: readLocation)
        self.isNeedApplySpeechConfigs = false
    }

    // Watch からの速度・音量変更を「次のブロックから」反映するために、
    // 現在のブロック列に焼き込まれているデフォルト話者の rate/volume を覚えておく
    // (倍率 = 新しい値 ÷ 焼き込み値 を SpeechBlockSpeaker に渡すため)
    private var bakedDefaultSpeakerRate: Float = AVSpeechUtteranceDefaultSpeechRate
    private var bakedDefaultSpeakerVolume: Float = 1.0

    private func recordBakedDefaultSpeakerConfig() {
        RealmUtil.RealmBlock { (realm) -> Void in
            guard let speakerSetting = RealmGlobalState.GetInstanceWith(realm: realm)?.defaultSpeakerWith(realm: realm) else { return }
            bakedDefaultSpeakerRate = speakerSetting.rate
            bakedDefaultSpeakerVolume = speakerSetting.volume
        }
    }

    /// デフォルト話者の速度・音量の変更を、発話中のブロック列にも(次のブロックから)反映する。
    /// Realm 側の保存は呼び出し元が行う想定(保存だけだと反映は次の StartSpeech になるため、
    /// 発話中の変更用にこちらも呼ぶ)。ブロック列が組み直されると倍率は自動で 1.0 に戻り、
    /// その時には新しい設定値が焼き込まれているので二重適用にはならない。
    func applyLiveDefaultSpeakerConfig(rate: Float, volume: Float) {
        speaker.rateMultiplier = rate / max(0.01, bakedDefaultSpeakerRate)
        speaker.volumeMultiplier = volume / max(0.01, bakedDefaultSpeakerVolume)
    }
    
    func ApplyDefaultSpeakerSettingToAnnounceSpeaker() {
        RealmUtil.RealmBlock { (realm) -> Void in
            let defaultSpeaker:RealmSpeakerSetting
            if let globalStateDefaultSpeaker = RealmGlobalState.GetInstanceWith(realm: realm)?.defaultSpeakerWith(realm: realm) {
                defaultSpeaker = globalStateDefaultSpeaker
            }else{
                defaultSpeaker = RealmSpeakerSetting()
            }
            announceSpeaker.SetVoiceSettings(voiceIdentifier: defaultSpeaker.voiceIdentifier, language: defaultSpeaker.locale, pitch: defaultSpeaker.pitch, rate: defaultSpeaker.rate, volume: defaultSpeaker.volume)
        }
    }

    let queuedSetStoryStoryLock = NSLock()
    var queuedSetStoryStory:Story? = nil
    var queuedSetStoryCompletionArray:[((_ story:Story)->Void)] = []

    func SetStoryAsync(story:Story, withUpdateReadDate:Bool) {
        #if !os(watchOS)
        let queue = BookShelfTreeViewCell.staticRealmQueue
        #else
        let queue = DispatchQueue.main
        #endif
        RealmUtil.RealmDispatchQueueAsyncBlock(queue: queue) { (realm) in
            self.speaker.StopSpeech()
            let storyID = story.storyID
            let readLocation = story.readLocation(realm: realm)
            self.ApplyStoryToSpeaker(story: story, withMoreSplitTargets: self.withMoreSplitTargets, moreSplitMinimumLetterCount: self.moreSplitMinimumLetterCount, readLocation: readLocation)
            // self.ApplyStoryToSpeaker() はやたら重いので
            // この時点でqueueが入っているならやり直します。
            self.queuedSetStoryStoryLock.lock()
            if let queuedStory = self.queuedSetStoryStory, queuedStory.storyID != story.storyID {
                self.queuedSetStoryStoryLock.unlock()
                self.SetStoryAsync(story: queuedStory, withUpdateReadDate: withUpdateReadDate)
                return
            }
            self.queuedSetStoryStoryLock.unlock()

            self.storyID = storyID
            if withUpdateReadDate {
                self.updateReadDate(storyID: storyID, contentCount: story.content.unicodeScalars.count, readLocation: readLocation)
            }
            self.observeStory(storyID: self.storyID)
            self.observeBookmark(novelID: story.novelID)

            // queueに入っていたらしょうがないので再度自分を呼び出す(´・ω・`)
            self.queuedSetStoryStoryLock.lock()
            if let queuedStory = self.queuedSetStoryStory, queuedStory.storyID != story.storyID {
                self.queuedSetStoryStoryLock.unlock()
                self.SetStoryAsync(story: queuedStory, withUpdateReadDate: withUpdateReadDate)
                return
            }
            self.queuedSetStoryStory = nil
            let completionArray = self.queuedSetStoryCompletionArray
            self.queuedSetStoryCompletionArray.removeAll()
            self.queuedSetStoryStoryLock.unlock()
            for completion in completionArray {
                completion(story)
            }
            self.AnnounceSetStory(story: story)
        }
    }
    
    func AnnounceSetStory(story:Story) {
        for case let delegate as StorySpeakerDeletgate in self.delegateArray.allObjects {
            delegate.storySpeakerStoryChanged(story: story)
        }
    }

    func EnqueueSetStory(story:Story, withUpdateReadDate:Bool, completion:((_ story:Story)->Void)?) {
        queuedSetStoryStoryLock.lock()
        let currentQueuedStory = queuedSetStoryStory
        queuedSetStoryStory = story
        if let completion = completion {
            queuedSetStoryCompletionArray.append(completion)
        }
        queuedSetStoryStoryLock.unlock()
        if currentQueuedStory == nil {
            SetStoryAsync(story: story, withUpdateReadDate: withUpdateReadDate)
        }
    }

    // 読み上げに用いられる小説の章を設定します。
    // 読み上げが行われていた場合、読み上げは停止します。
    func SetStory(story:Story, withUpdateReadDate:Bool, completion:((_ story:Story)->Void)? = nil) {
        #if !os(watchOS)
        // iPhone側ウィジェット(ランチャー)のための先取り通知。
        // currentReadingNovelID の書き込みは SetStory の重い非同期処理の完了後なので、
        // 「小説を開いてすぐホーム画面へ」だと書き込みが間に合わず、バックグラウンドからの
        // ウィジェット再読込は OS に間引かれて前の小説のまま残ることがある。
        // 読書対象が変わることが確定したこの時点で先にウィジェット側へ知らせておく
        if withUpdateReadDate {
            PhoneWidgetDataUpdater.noteReadingNovel(novelID: story.novelID)
        }
        #endif
        EnqueueSetStory(story: story, withUpdateReadDate: withUpdateReadDate, completion: completion)
    }
    
    func ForceOverrideHungSpeakString(text:String) -> String {
        return text.replacingOccurrences(of: "*", with: " ")
    }
    
    func AddDelegate(delegate:StorySpeakerDeletgate) {
        self.delegateArray.add(delegate as AnyObject)
    }
    func RemoveDelegate(delegate:StorySpeakerDeletgate) {
        self.delegateArray.remove(delegate as AnyObject)
    }
    
    func registerAudioNotifications() {
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(audioSessionDidInterrupt(notification:)), name: AVAudioSession.interruptionNotification, object: nil)
        center.addObserver(self, selector: #selector(didChangeAudioSessionRoute(notification:)), name:    AVAudioSession.routeChangeNotification, object: nil)
        center.addObserver(self, selector: #selector(mediaServicesWereReset(notification:)), name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
    }
    func unregistAudioNotifications() {
        let center = NotificationCenter.default
        center.removeObserver(self)
    }
    
    func observeSpeechWaitSetting() {
        DispatchQueue.main.async {
            RealmUtil.RealmBlock { (realm) -> Void in
                guard let speechWaitSettings = RealmSpeechWaitConfig.GetAllObjectsWith(realm: realm) else { return }
                self.speechWaitSettingNotificationToken = speechWaitSettings.observe({ (changes) in
                    switch changes {
                    case .error(_):
                        break
                    case .initial(_):
                        break
                    case .update(_, _, _, _):
                        self.isNeedApplySpeechConfigs = true
                    }
                })
            }
        }
    }
    
    func observeSpeechModSetting() {
        DispatchQueue.main.async {
            RealmUtil.RealmBlock { (realm) -> Void in
                guard let modSettings = RealmSpeechModSetting.GetAllObjectsWith(realm: realm) else { return }
                self.speechModSettingArrayObserverToken = modSettings.observe({ [weak self] (change) in
                    guard let self = self else { return }
                    switch change {
                    case .update(_, _, _, _):
                        self.isNeedApplySpeechConfigs = true
                    case .initial(_):
                        break
                    case .error(_):
                        break
                    }
                })
            }
        }
    }
    
    func observeGlobalState() {
        DispatchQueue.main.async {
            RealmUtil.RealmBlock { (realm) -> Void in
                guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm) else {
                    return
                }
                self.globalStateObserverToken = globalState.observe({ [weak self] (change) in
                    guard let self = self else { return }
                    switch change {
                    case .change(_, let propertys):
                        for property in propertys {
                            if property.name == "isMixWithOthersEnabled" || property.name == "isDuckOthersEnabled" {
                                guard let oldValue = property.oldValue as? Bool, let newValue = property.newValue as? Bool else { continue }
                                if oldValue != newValue {
                                    self.audioSessionInit(isActive: false)
                                    break
                                }
                            }else if property.name == "isPlaybackDurationEnabled" || property.name == "isShortSkipEnabled" {
                                self.DisableMPRemoteCommandCenterEvents()
                                self.EnableMPRemoteCommandCenterEvents()
                                RealmUtil.RealmBlock { (realm) -> Void in
                                    if property.name == "isPlaybackDurationEnabled" && self.speaker.isSpeaking, let story = RealmStoryBulk.SearchStoryWith(realm: realm, storyID: self.storyID) {
                                        self.updatePlayngInfo(realm: realm, story: story)
                                    }
                                }
                            }else if property.name == "isSpeechWaitSettingUseExperimentalWait" {
                                self.isNeedApplySpeechConfigs = true
                            }else if ["isOverrideRubyIsEnabled", "notRubyCharactorStringArray", "isIgnoreURIStringSpeechEnabled", "isDisableNarouRuby"].contains(property.name) {
                                self.isNeedApplySpeechConfigs = true
                                return
                            }
                        }
                    default:
                        break
                    }
                })
            }
        }
    }
    func observeBookmark(novelID:String) {
        DispatchQueue.main.async {
            RealmUtil.RealmBlock { (realm) -> Void in
                if self.bookmarkObserverNovelID == novelID { return }
                self.bookmarkObserverNovelID = novelID
                guard let bookmark = RealmBookmark.SearchObjectFromWith(realm: realm, type: .novelSpeechLocation, hint: novelID) else { return }
                self.bookmarkObserverToken = bookmark.observe { [weak self] (change) in
                    guard let self = self else { return }
                    switch change {
                    case .change(let value, let properties):
                        for property in properties {
                            if property.name == "location", let newLocation = property.newValue as? Int, let newObj = value as? RealmBookmark, newObj.chapterNumber == RealmStoryBulk.StoryIDToChapterNumber(storyID: self.storyID) {
                                self.speaker.SetSpeechLocation(location: newLocation)
                                self.willSpeakRange(range: NSMakeRange(newLocation, 0))
                            }
                        }
                    default:
                        break
                    }
                }
            }
        }
    }
    
    func observeStory(storyID:String) {
        DispatchQueue.main.async {
            if self.storyObserverStoryID == storyID { return }
            self.storyObserverStoryID = storyID
            let targetBulkID = RealmStoryBulk.CreateUniqueBulkID(novelID: RealmStoryBulk.StoryIDToNovelID(storyID: storyID), chapterNumber: RealmStoryBulk.StoryIDToChapterNumber(storyID: storyID))
            if self.storyObserverStoryBulkID == targetBulkID { return }
            self.storyObserverStoryBulkID = targetBulkID
            RealmUtil.RealmBlock { (realm) -> Void in
                guard let storyBulk = RealmStoryBulk.SearchStoryBulkWith(realm: realm, storyID: storyID) else { return }
                self.storyObserverToken = storyBulk.observe({ [weak self] (change) in
                    guard let self = self else { return }
                    let chapterNumber = RealmStoryBulk.StoryIDToChapterNumber(storyID: self.storyObserverStoryID)
                    switch change {
                    case .error(_):
                        break
                    case .change(_, let properties):
                        for property in properties {
                            if property.name == "storyListAsset", let newValue = property.newValue as? CreamAsset, let storyArray = RealmStoryBulk.StoryCreamAssetToStoryArray(asset: newValue), let story = RealmStoryBulk.StoryBulkArrayToStory(storyArray: storyArray, chapterNumber: chapterNumber), story.chapterNumber == chapterNumber, story.content != self.speaker.displayText {
                                DispatchQueue.global(qos: .userInitiated).async {
                                    self.speaker.SetStory(story: story)
                                }
                            }
                        }
                    case .deleted:
                        break
                    }
                })
            }
        }
    }
    
    func observeSpeakerSetting() {
        RealmUtil.RealmBlock { (realm) -> Void in
            self.speakerSettingObserverToken = RealmSpeakerSetting.GetAllObjectsWith(realm: realm)?.observe({ (change) in
                switch change {
                case .update(_, deletions: _, insertions: _, modifications: _):
                    self.isNeedApplySpeechConfigs = true
                case .error(_):
                    break
                case .initial(_):
                    break
                }
            })
        }
    }
    
    /// 中断される直前に読み上げていたか(アラームや電話が終わった後に戻すため)。
    private var wasSpeakingBeforeInterruption = false

    /// 戻る時に、話者が「音声を止まった所まで飛ばせる」か。
    /// 飛ばせる時だけブロックの頭から頼み直す(そうしないと丸ごと聞き直しになる)。
    private var canSkipOnResume = false


    /// ★アラームや電話で音声セッションが取り上げられた時。
    ///
    /// 以前はダミー音の抑止しかしておらず、読み上げ自体は止めていなかった。
    /// VOICEVOX は AVAudioEngine で鳴らしているため、中断されるとエンジンが止まり、
    /// 撃ってあるバッファの再生完了コールバックが二度と来ない。
    /// その結果、
    ///   ・音は出ていないのに読み上げ位置だけが進む(位置は経過時間から按分しているため)
    ///   ・次のブロックへ進めないまま固まる
    ///   ・画面は「⏸」= 再生中のつもり、裏の作り足しも回りっぱなし
    /// という、アラームを止めても戻ってこない状態になっていた(実機で確認)。
    ///
    /// 中断されたら素直に読み上げを止め、画面の状態と実際を合わせる。
    /// 音声セッションは落とさない(すぐ戻せるように)。
    @objc func audioSessionDidInterrupt(notification:Notification) {
        guard let type = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber else {
            return
        }
        let typeIntValue = type.intValue
        let beganType = Int(AVAudioSession.InterruptionType.began.rawValue)
        let endedType = Int(AVAudioSession.InterruptionType.ended.rawValue)
        let options: AVAudioSession.InterruptionOptions
        if let rawOptions = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? NSNumber {
            options = AVAudioSession.InterruptionOptions(rawValue: rawOptions.uintValue)
        } else {
            options = []
        }
        // この通知が来るスレッドは決まっていないが、この先で Realm と画面を触るのでメインに寄せる。
        DispatchQueue.main.async {
            if typeIntValue == beganType {
                SpeechBlockSpeaker.setAudioSessionInterrupted(true)
                self.dummySoundLooper.stopPlay()
                self.wasSpeakingBeforeInterruption = self.isPlayng
                guard self.wasSpeakingBeforeInterruption else { return }
                AppInformationLogger.AddLog(
                    message: "[読み上げ] 他の音(アラーム等)に割り込まれたので読み上げを止めました",
                    isForDebug: true)
                // ★止める前に、どこまで鳴っていたかを控えさせる。
                // 戻る時はブロックの頭から頼み直す(そうしないと作り置きが当たらない)が、
                // 鳴らす時にここまで音声を飛ばすので、聞き直しは数秒で済む。
                self.canSkipOnResume = self.speaker.noteInterruptedForResume()
                RealmUtil.RealmBlock { (realm) -> Void in
                    self.StopSpeech(realm: realm, stopAudioSession: false)
                }
            } else if typeIntValue == endedType {
                SpeechBlockSpeaker.setAudioSessionInterrupted(false)
                guard self.wasSpeakingBeforeInterruption else { return }
                self.wasSpeakingBeforeInterruption = false
                // 「戻してよい」とOSが言っている時だけ戻す。
                // 言っていない時は止まったままだが、上で止めてある(=画面も「▶」)ので、
                // 押せばそのまま続きから始まる。
                guard options.contains(.shouldResume) else { return }
                self.dummySoundLooper.startPlay()
                // ★ブロックの頭から頼み直すのは、話者が「音声を飛ばせる」時だけ。
                //
                // VOICEVOX は、途中の位置から頼み直すとその位置から末尾までが
                // 「別の本文」になって作り置きが当たらず、合成のやり直しになる
                // (実機で「アラームを止めた瞬間には声が出ない」として確認)。
                // なのでブロック丸ごとで頼み直し、鳴らす時に止まった所まで飛ばしてもらう。
                //
                // システムの音声(AVSpeechSynthesizer)は合成と再生が一体で、
                // 飛ばす手段が無い代わりに途中から頼んでも何の損も無い。
                // ここで頭から頼み直すと、ただ丸ごと聞き直しになるだけなのでやらない。
                if self.canSkipOnResume {
                    self.speaker.RewindToCurrentBlockStart()
                }
                self.canSkipOnResume = false
                RealmUtil.RealmBlock { (realm) -> Void in
                    self.setReadLocationWith(realm: realm, location: self.speaker.currentLocation)
                    self.StartSpeech(realm: realm, withMaxSpeechTimeReset: false,
                                     callerInfo: "audioSessionDidInterrupt(ended)",
                                     isNeedRepeatSpeech: self.isNeedRepeatSpeech)
                }
            }
        }
    }
    
    /// ★iOS の音を一手に扱っている mediaserverd が落ちて再起動した時。
    ///
    /// アプリの落ち度ではなく OS 側の事故だが、壊れ方が広い。再起動すると
    ///   ・AVAudioSession の設定(カテゴリ・モード・有効/無効)が初期値に戻る
    ///   ・AVAudioEngine / AVAudioPlayerNode / AVAudioUnit が全て無効になる
    ///   ・AVSpeechSynthesizer も無効になる
    ///   ・ダミー音の AVAudioPlayer も無効になる
    /// ので、繋ぎ直しでは足りず、**捨てて作り直す**しかない(Apple の案内も同じ)。
    ///
    /// 気づかずに放置すると「以後この起動では二度と音が鳴らない」になる。
    /// 頻度は低いが、起きた時の壊れ方が全部なので拾っておく。
    ///
    /// 割り込み(アラーム等)と違い、音を横取りした相手が居るわけではないので、
    /// 作り直した後は読んでいた続きから再開してよい
    /// (shouldResume を待つ相手が居ない)。
    @objc func mediaServicesWereReset(notification:Notification) {
        DispatchQueue.main.async {
            let wasSpeaking = self.isPlayng
            AppInformationLogger.AddLog(
                message: "[読み上げ] 音まわりのシステムが再起動したので、作り直しました"
                    + (wasSpeaking ? "(読み上げは続きから再開します)" : ""),
                isForDebug: false)
            RealmUtil.RealmBlock { (realm) -> Void in
                // セッションはもう有効ではないので、落としに行く必要は無い。
                self.StopSpeech(realm: realm, stopAudioSession: false)
            }
            // 無効になったオブジェクトを捨てる。
            self.dummySoundLooper.discardPlayer()
            self.speaker.reloadSynthesizer()
            StorySpeaker.currentActive = false
            // 「設定されない値」に戻して、モードを必ず入れ直させる
            // (再起動でOS側の設定は消えているのに、こちらの控えだけが残っていると
            //  「同じだから設定不要」と判断して入れ直さなくなる)。
            StorySpeaker.currentMode = AVAudioSession.Mode.spokenAudio
            StorySpeaker.audioSessionDeactivateGeneration += 1
            // カテゴリとモードは初期値に戻っているので入れ直す。
            self.audioSessionInit(isActive: false)
            guard wasSpeaking else { return }
            RealmUtil.RealmBlock { (realm) -> Void in
                self.StartSpeech(realm: realm, withMaxSpeechTimeReset: false,
                                 callerInfo: "mediaServicesWereReset()",
                                 isNeedRepeatSpeech: self.isNeedRepeatSpeech)
            }
        }
    }

    func isCarPlayConnected() -> Bool {
        return AVAudioSession.sharedInstance().currentRoute.outputs.contains(where: { $0.portType == .carAudio })
    }

    static func isExternalPlaybackRoute(portTypes:[AVAudioSession.Port]) -> Bool {
        return portTypes.contains(where: {
            $0 == .headphones
                || $0 == .bluetoothA2DP
                || $0 == .bluetoothHFP
                || $0 == .carAudio
        })
    }

    private func audioRouteOutputSummary(outputs:[AVAudioSessionPortDescription]) -> String {
        if outputs.isEmpty { return "none" }
        return outputs.map { $0.portType.rawValue }.joined(separator: ",")
    }

    private func audioRouteChangeReasonDescription(_ reason:AVAudioSession.RouteChangeReason?) -> String {
        guard let reason = reason else { return "nil" }
        switch reason {
        case .unknown:
            return "unknown"
        case .newDeviceAvailable:
            return "newDeviceAvailable"
        case .oldDeviceUnavailable:
            return "oldDeviceUnavailable"
        case .categoryChange:
            return "categoryChange"
        case .override:
            return "override"
        case .wakeFromSleep:
            return "wakeFromSleep"
        case .noSuitableRouteForCategory:
            return "noSuitableRouteForCategory"
        case .routeConfigurationChange:
            return "routeConfigurationChange"
        @unknown default:
            return "unknown(\(reason.rawValue))"
        }
    }

    private func audioRouteChangeLogAppendix(previousOutputs:[AVAudioSessionPortDescription], currentOutputs:[AVAudioSessionPortDescription], reason:AVAudioSession.RouteChangeReason?) -> [String:String] {
        return [
            "reason": audioRouteChangeReasonDescription(reason),
            "previousOutputs": audioRouteOutputSummary(outputs: previousOutputs),
            "currentOutputs": audioRouteOutputSummary(outputs: currentOutputs),
            "storyID": storyID,
            "currentLocation": "\(speaker.currentLocation)",
            "isPlaying": "\(isPlayng)",
            "currentActive": "\(StorySpeaker.currentActive)",
            "currentMode": StorySpeaker.currentMode.rawValue,
            "isMainThread": "\(Thread.isMainThread)",
        ]
    }
    
    @objc func didChangeAudioSessionRoute(notification:Notification) {
        guard let previousDesc = notification.userInfo?[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription else {
            return
        }
        let reasonNumber = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? NSNumber
        let reason = reasonNumber.flatMap { AVAudioSession.RouteChangeReason(rawValue: $0.uintValue) }
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        let isExternalRouteChange = Self.isExternalPlaybackRoute(portTypes: outputs.map { $0.portType }) || Self.isExternalPlaybackRoute(portTypes: previousDesc.outputs.map { $0.portType })
        let routeChangeStartedAt = Date()
        defer {
            if isExternalRouteChange {
                var appendix = audioRouteChangeLogAppendix(previousOutputs: previousDesc.outputs, currentOutputs: outputs, reason: reason)
                appendix["elapsedSec"] = String(format: "%.3f", Date().timeIntervalSince(routeChangeStartedAt))
                AppInformationLogger.AddLog(message: "Bluetooth/ヘッドフォン関連の routeChange 処理を終了しました", appendix: appendix, isForDebug: true)
            }
        }
        if Self.isExternalPlaybackRoute(portTypes: outputs.map { $0.portType }) {
            if !Self.isExternalPlaybackRoute(portTypes: previousDesc.outputs.map { $0.portType }) {
                // ヘッドフォンが刺さった
            }
        }else{
            if Self.isExternalPlaybackRoute(portTypes: previousDesc.outputs.map { $0.portType }) {
                // ヘッドフォンが抜けた
                let appendix = audioRouteChangeLogAppendix(previousOutputs: previousDesc.outputs, currentOutputs: outputs, reason: reason)
                if self.isPlayng == false {
                    AppInformationLogger.AddLog(message: "Bluetooth/ヘッドフォン出力切断を検出しましたが読み上げ中ではないため停止処理は行いません", appendix: appendix, isForDebug: true)
                    return
                }
                AppInformationLogger.AddLog(message: "Bluetooth/ヘッドフォン出力切断により読み上げ停止処理を開始します", appendix: appendix, isForDebug: true)
                NiftyUtility.DispatchSyncMainQueue {
                    RealmUtil.RealmBlock { (realm) -> Void in
                        self.StopSpeech(realm: realm, stopAudioSession:true) {
                            self.SkipBackward(realm: realm, length: 25) {
                                RealmUtil.RealmBlock { realm in
                                    self.setReadLocationWith(realm: realm, location: self.speaker.currentLocation)
                                    self.willSpeakRange(range: NSMakeRange(self.speaker.currentLocation, 0))
                                }
                            }
                        }
                    }
                }
            }
        }
        // CarPlayになっていたりした場合には mode を切り替えようとさせます
        audioSessionUpdate()
    }
    
    func RemoveUpdateReadDateWithoutNotifiningToken(token: NotificationToken) {
        self.updateDateWithoutNotifyingTokens.removeAll(where: {$0 == token})
    }
    
    func AddUpdateReadDateWithoutNotificationToken(token: NotificationToken) {
        if !self.updateDateWithoutNotifyingTokens.contains(token) {
            self.updateDateWithoutNotifyingTokens.append(token)
        }
    }
    
    func updateReadDate(storyID:String, contentCount:Int, readLocation:Int) {
        let novelID = RealmStoryBulk.StoryIDToNovelID(storyID: storyID)
        DispatchQueue.main.async { // TODO: withoutNotifying を使う時は thread をあわせる必要があるんだけど、元のthreadって main でいいんだっけってなチェック的なものはどこでするんだ？
            RealmUtil.Write(withoutNotifying: self.updateDateWithoutNotifyingTokens) { realm in
                if let novel = RealmNovel.SearchNovelWith(realm: realm, novelID: novelID) {
                    novel.lastReadDate = Date()
                    novel.m_readingChapterStoryID = storyID
                    novel.m_readingChapterContentCount = contentCount
                    novel.m_readingChapterReadingPoint = readLocation
                }
                if let globalState = RealmGlobalState.GetInstanceWith(realm: realm), globalState.currentReadingNovelID != novelID {
                    globalState.currentReadingNovelID = novelID
                }
            }
            #if !os(watchOS)
            // iPhone側ウィジェット(ランチャーの小説名・進捗)を追従させる。
            // Realm 観測だけだと、この書き込みがバックグラウンド移行後に完了した場合などに
            // 取りこぼすことがあるので、書き込み元からも直接更新を叩いておく
            PhoneWidgetDataUpdater.updateSoon()
            #endif
        }
    }
    
    var prevObserveSpeechConfigNovelID = ""
    private func manualDialogueChanged(novelID: String) {
        isNeedApplySpeechConfigs = true
        if RealmStoryBulk.StoryIDToNovelID(storyID: storyID) == novelID {
            // Advance existing playback generations so late old synthesis cannot re-enter the queue.
            // StopSpeech preserves completed WAV caches; resume prepares the edited page again.
            RealmUtil.RealmBlock { realm in self.StopSpeech(realm: realm, stopAudioSession: true) }
        }
        // A running generator owns an immutable revision. Stop it rather than mutate settings
        // concurrently with synthesis; the next start builds a fresh settings snapshot.
        VoicevoxCacheGenerator.shared.stopForDialogueChange(novelID:novelID)
    }

    func observeSpeechConfig(novelID:String) {
        if prevObserveSpeechConfigNovelID == novelID { return }
        DispatchQueue.main.async {
            self.prevObserveSpeechConfigNovelID = novelID
            RealmUtil.RealmBlock { realm in
                self.manualDialogueObserverTokens = [
                    DialogueRuleStore.observe(realm: realm, novelID: novelID) { [weak self] in
                        self?.manualDialogueChanged(novelID: novelID)
                    }
                ] + ManualDialoguePlaybackObservation.observe(realm:realm,novelID:novelID){[weak self] in
                    self?.manualDialogueChanged(novelID:novelID)
                }
            }
            RealmUtil.RealmBlock { (realm) -> Void in
                guard let defaultSpeakerSetting = RealmGlobalState.GetInstanceWith(realm: realm)?.defaultSpeakerWith(realm: realm) else { return }
                self.defaultSpeakerSettingObserverToken = defaultSpeakerSetting.observe { [weak self] (change) in
                    guard let self = self else { return }
                    self.isNeedApplySpeechConfigs = true
                }
            }
            RealmUtil.RealmBlock { (realm) -> Void in
                guard let allSpeechSectionConfigArray = RealmSpeechSectionConfig.GetAllObjectsWith(realm: realm) else { return }
                self.speechSectionConfigArrayObserverToken = allSpeechSectionConfigArray.observe({ [weak self] (change) in
                    guard let self = self else { return }
                    switch change {
                    case .initial(_):
                        break
                    case .update(let sectionConfigArray, let deletions, _, _):
                        if deletions.count > 0 {
                            self.isNeedApplySpeechConfigs = true
                            return
                        }
                        for sectionConfig in sectionConfigArray {
                            if sectionConfig.targetNovelIDArray.count <= 0 || sectionConfig.targetNovelIDArray.contains(novelID) {
                                self.isNeedApplySpeechConfigs = true
                                return
                            }
                        }
                    case .error(_):
                        break
                    }
                })
            }
        }
    }

    static let AudioSessionCategorySettingKey = "AudioSessionCategorySettingKey"
    @objc static func GetAudioSessionCategorySetting() -> AVAudioSession.Category {
        let defaults = UserDefaults.standard
        defaults.register(defaults: [AudioSessionCategorySettingKey: AVAudioSession.Category.playback.rawValue])
        switch defaults.string(forKey: AudioSessionCategorySettingKey) {
        case AVAudioSession.Category.ambient.rawValue : return .ambient
        case AVAudioSession.Category.soloAmbient.rawValue : return .soloAmbient
        case AVAudioSession.Category.playback.rawValue : return .playback
        case AVAudioSession.Category.record.rawValue : return .record
        case AVAudioSession.Category.playAndRecord.rawValue : return .playAndRecord
        case AVAudioSession.Category.multiRoute.rawValue : return .multiRoute
        default: return .playback
        }
    }
    static func SetAudioSessionCategorySetting(category:AVAudioSession.Category) {
        let defaults = UserDefaults.standard
        defaults.set(category.rawValue, forKey: AudioSessionCategorySettingKey)
    }
    static let AudioSessionModeSettingKey = "AudioSessionModeSettingKey"
    @objc static func GetAudioSessionModeSetting() -> AVAudioSession.Mode {
        let defaults = UserDefaults.standard
        defaults.register(defaults: [AudioSessionModeSettingKey: AVAudioSession.Mode.default.rawValue])
        if #available(iOS 26.0, *) {
            switch defaults.string(forKey: AudioSessionModeSettingKey) {
            case AVAudioSession.Mode.default.rawValue : return .default
            case AVAudioSession.Mode.gameChat.rawValue : return .gameChat
            case AVAudioSession.Mode.videoChat.rawValue : return .videoChat
            case AVAudioSession.Mode.measurement.rawValue : return .measurement
            case AVAudioSession.Mode.moviePlayback.rawValue : return .moviePlayback
            case AVAudioSession.Mode.voiceChat.rawValue : return .voiceChat
            case AVAudioSession.Mode.spokenAudio.rawValue : return .spokenAudio
            case AVAudioSession.Mode.videoRecording.rawValue : return .videoRecording
            case AVAudioSession.Mode.voicePrompt.rawValue : return .voicePrompt
            #if !os(watchOS)
            case AVAudioSession.Mode.shortFormVideo.rawValue : return .shortFormVideo
            #endif
            default: return .default
            }
        } else {
            switch defaults.string(forKey: AudioSessionModeSettingKey) {
            case AVAudioSession.Mode.default.rawValue : return .default
            case AVAudioSession.Mode.gameChat.rawValue : return .gameChat
            case AVAudioSession.Mode.videoChat.rawValue : return .videoChat
            case AVAudioSession.Mode.measurement.rawValue : return .measurement
            case AVAudioSession.Mode.moviePlayback.rawValue : return .moviePlayback
            case AVAudioSession.Mode.voiceChat.rawValue : return .voiceChat
            case AVAudioSession.Mode.spokenAudio.rawValue : return .spokenAudio
            case AVAudioSession.Mode.videoRecording.rawValue : return .videoRecording
            case AVAudioSession.Mode.voicePrompt.rawValue : return .voicePrompt
            default: return .default
            }
        }
    }
    static func SetAudioSessionModeSetting(mode:AVAudioSession.Mode) {
        let defaults = UserDefaults.standard
        defaults.set(mode.rawValue, forKey: AudioSessionModeSettingKey)
    }
    
    static var currentMode = AVAudioSession.Mode.spokenAudio // 設定されない値を初期値とします
    static var currentActive = true
    // オーディオセッションを deactivate する度に増える世代。
    // この世代をまたいで生き残った AVSpeechSynthesizer は内部オーディオエンジンが切れて
    // 固着(synth wedge)しうるので、speak 直前に作り直す判定に使う(Speaker.Speech)。
    // Speaker へは SpeakerAudioSessionCoordinator 経由で渡す(下部 extension)。
    static var audioSessionDeactivateGeneration = 0
    // speak 直前に「セッションが落ちていたら同期的に立て直す」ための軽量アクティブ化。
    // 通常の audioSessionInit は category/mode 設定や Realm 参照を伴い、StartSpeech から
    // 非同期で呼ばれるため「resume 直後の最初の speak がセッション復帰前に刺さって固着する」隙がある。
    // それを埋めるため、ここでは setActive(true) のみを同期実行する(落ちている時だけ働く)。
    static func ensureAudioSessionActiveForSpeechSynchronously() {
        if currentActive { return }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setActive(true, options: [])
            currentActive = true
        } catch {
            NSLog("NovelSpeaker: ensureAudioSessionActiveForSpeechSynchronously setActive(true) failed: \(error.localizedDescription)")
        }
    }
    // AVAudioSession.routeChangeNotification を受けたなどの時に、
    // CarPlay であったのなら Mode を変更したりする
    func audioSessionUpdate() {
        audioSessionInit(isActive: StorySpeaker.currentActive)
    }

    func audioSessionInit(isActive:Bool) {
        var option:UInt = 0
        RealmUtil.RealmBlock { (realm) -> Void in
            guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm) else { return }
            if globalState.isMixWithOthersEnabled {
                option = AVAudioSession.CategoryOptions.mixWithOthers.rawValue
                if globalState.isDuckOthersEnabled {
                    option |= AVAudioSession.CategoryOptions.duckOthers.rawValue
                }
            }
        }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(AVAudioSession.Category.playback, options: AVAudioSession.CategoryOptions(rawValue: option))
            //try session.setCategory(StorySpeaker.GetAudioSessionCategorySetting(), options: AVAudioSession.CategoryOptions(rawValue: option))
        }catch{
            print("AVAudioSession setCategory(playback) failed.")
        }

        let mode:AVAudioSession.Mode
        if NovelSpeakerUtility.IsCarPlayModeToVoicePrompt() && self.isCarPlayConnected() {
            mode = .voicePrompt
        }else{
            mode = .default
        }
        if mode != StorySpeaker.currentMode {
            do {
                // setMode には「設定したい新しい mode」を渡す必要がある。
                // 以前は誤って直前の値 currentMode を渡しており、実際に設定される mode が常に
                // 1手前にずれていた(例: CarPlay 接続時に .voicePrompt ではなく直前の .default が
                // 設定されてしまい、CarPlay 用 voicePrompt 指定が効かない・切断後に固着する等)ため修正。
                try session.setMode(mode)
                StorySpeaker.currentMode = mode
                //try session.setMode(StorySpeaker.GetAudioSessionModeSetting())
            }catch{
                print("AVAudioSession setMode(default) failed.")
            }
        }
        do {
            let options:AVAudioSession.SetActiveOptions
            if isActive {
                options = []
            }else{
                options = [AVAudioSession.SetActiveOptions.notifyOthersOnDeactivation]
            }
            let wasActive = StorySpeaker.currentActive
            try session.setActive(isActive, options: options)
            StorySpeaker.currentActive = isActive
            if isActive == false && wasActive == true {
                // deactivate したので世代を進める(またいだ synth は次の speak 直前に作り直される)。
                StorySpeaker.audioSessionDeactivateGeneration += 1
            }
        }catch{
            print("AVAudioSession setActive(\(isActive ? "true" : "false")) failed.")
            AppInformationLogger.AddLog(message: "AVAudioSession setActive に失敗しました", appendix: [
                "isActive": "\(isActive)",
                "currentActive": "\(StorySpeaker.currentActive)",
                "currentMode": StorySpeaker.currentMode.rawValue,
                "error": error.localizedDescription,
            ], isForDebug: true)
        }
    }
    
    func AnnounceSpeech(text:String, completion:(()->Void)? = nil) {
        announceSpeaker.StartAnnounce(text: text, completion: completion)
    }
    
    func prepareAnnouncementsForNewPlayback() {
        exhaustionAnnouncement.invalidate()
        announceSpeaker.StopAnnounce()
    }

    var isNeedRepeatSpeech:Bool = false
    func StartSpeech(realm: Realm, withMaxSpeechTimeReset:Bool, callerInfo:String?, isNeedRepeatSpeech:Bool,
                     continuingSession: VoicevoxSynthesisSession? = nil) {
        prepareAnnouncementsForNewPlayback()
        if !withMaxSpeechTimeReset,
           speaker.speechBlockArray.contains(where: { $0.type == "VOICEVOX" }),
           let session = speaker.speaker.voicevoxSynthesisSession,
           !VoicevoxCore.shared.isSynthesisSessionCurrent(session) { return }
        self.isNeedRepeatSpeech = isNeedRepeatSpeech
        if (self.isMaxSpeechTimeExceeded && (!withMaxSpeechTimeReset)) {
            return
        }
        if let story = RealmStoryBulk.SearchStoryWith(realm: realm, storyID: self.storyID) {
            updatePlayngInfo(realm: realm, story: story)
            // story をここでも参照するので怪しくこの if の中に入れます
            // A chapter opened under a different storefront must be prepared again on
            // the next start. Do not replace the block array during playback.
            preparedDefaultSpeakerSelectionLock.lock()
            let preparedSelection = preparedDefaultSpeakerSelection
            preparedDefaultSpeakerSelectionLock.unlock()
            let selectionChanged = preparedSelection.map {
                $0 != defaultSpeakerSelection(realm: realm, novelID: story.novelID)
            } ?? false
            if self.isNeedApplySpeechConfigs || (!self.isPlayng && (self.speaker.storyNeedsStorefrontRefresh || selectionChanged)) {
                self.ApplyStoryToSpeaker(story: story, withMoreSplitTargets: self.withMoreSplitTargets, moreSplitMinimumLetterCount: self.moreSplitMinimumLetterCount, readLocation: story.readLocation(realm: realm))
                self.isNeedApplySpeechConfigs = false
            }
            if withMaxSpeechTimeReset == true {
                // withMaxSpeechTimeReset == true なら、ユーザからの手動操作であるという事として
                // 読み上げ位置を更新します。
                self.updateReadDate(storyID: story.storyID, contentCount: story.content.unicodeScalars.count, readLocation: story.readLocation(realm: realm))
            }
        }
        for case let delegate as StorySpeakerDeletgate in self.delegateArray.allObjects {
            delegate.storySpeakerStartSpeechEvent(storyID: self.storyID)
        }
        #if !os(watchOS)
        // VOICEVOX の一時分は「今読んでいる小説のための物」と決めてある。
        // 別の小説を読み始めたので、それ以外の分は捨てる。
        // (開いただけでは捨てない。目次を見ただけで作り直しになるため)
        let speakingNovelID = RealmStoryBulk.StoryIDToNovelID(storyID: self.storyID)
        DispatchQueue.global(qos: .utility).async {
            VoicevoxTemporaryAudio.handlePlaybackStarted(novelID: speakingNovelID)
        }
        #endif
        DispatchQueue.global(qos: .userInitiated).async {
            self.audioSessionInit(isActive: true)
        }
        #if !os(watchOS)
        if let globalState = RealmGlobalState.GetInstanceWith(realm: realm) {
            let isNeedDisableIdleTimerWhenSpeechTime = globalState.isNeedDisableIdleTimerWhenSpeechTime
            DispatchQueue.main.async {
                AppIdleTimerCoordinator.shared.set(isNeedDisableIdleTimerWhenSpeechTime,owner:"speech-playback")
            }
        }
        #endif
        if withMaxSpeechTimeReset {
            startMaxSpeechInSecTimer(realm: realm)
        }
        BehaviorLogger.AddLog(description: "StartSpeech()", data: [
            "page" : RealmStoryBulk.StoryIDToChapterNumber(storyID: self.storyID),
            "novelUrl" : RealmStoryBulk.StoryIDToNovelID(storyID: self.storyID),
            "location" : self.speaker.currentLocation,
            "呼び出し元" : callerInfo ?? "不明",
            "連続再生時間のリセット": withMaxSpeechTimeReset ? "true" : "false",
        ])
        dummySoundLooper.startPlay()
        speaker.StartSpeech(continuingSession: continuingSession)
        if var info = MPNowPlayingInfoCenter.default().nowPlayingInfo {
            info[MPNowPlayingInfoPropertyPlaybackRate] = isPlayng ? 1.0 : 0.0
            MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        }
    }
    
    func StopAudioSession() {
        let audioSession = AVAudioSession.sharedInstance()
        DispatchQueue.global(qos: .userInteractive).async {
            do {
                try audioSession.setActive(false, options: [AVAudioSession.SetActiveOptions.notifyOthersOnDeactivation])
                StorySpeaker.currentActive = false
                // deactivate したので世代を進める。これをまたいだ synth は次の speak 直前に作り直される。
                StorySpeaker.audioSessionDeactivateGeneration += 1
            }catch(let err){
                print("audioSession.setActive(false) failed: \(err.localizedDescription)")
                AppInformationLogger.AddLog(message: "AVAudioSession deactivate に失敗しました", appendix: [
                    "currentActive": "\(StorySpeaker.currentActive)",
                    "currentMode": StorySpeaker.currentMode.rawValue,
                    "error": err.localizedDescription,
                ], isForDebug: true)
                // deactivate に失敗した場合も synth は固着しうる(下で reloadSynthesizer している)ので、
                // 他の synth も次の speak 直前に作り直されるよう世代を進めておく。
                StorySpeaker.audioSessionDeactivateGeneration += 1
                // このエラーが発生した後、読み上げが失敗し続けてしまう場合があります。
                // そのような場合、AVSpeechSynthesizer を作り直さないと問題は解消しないようです。
                // ただ、このエラーは上記の問題を踏まなかった場合でも発生する場合があります(というか、上記の問題以外の問題で発生する場合の方が多いようです)。
                // その場合、下記の reloadSynthesizer() をする必要は無いので回避したいのですが、
                // 回避する方法が思いつかない……
                // err を参照しても同じエラーみたい(localizedDescription で出てくるエラーが「操作を完了できませんでした。（OSStatusエラー560030580）」の固定値みたいなのでそれぞれの違いが判断できない)ので頼れないので詰んだ感じ。(´・ω・`)
                DispatchQueue.main.async {
                    self.speaker.reloadSynthesizer()
                }
                // で、作り直した後に一度でも発話しておかないと、最初の発話時に時間がかかるんじゃないかな？
                // と、思ったんですがどうやらそういう小細工は必要なさそうでした。どういう事なんだ。(´・ω・`)
                //self.speaker.resetRegisterdVoices()
            }
        }
    }
    
    // 読み上げを停止します。読み上げ位置が更新されます。
    func StopSpeech(realm: Realm, stopAudioSession:Bool, flowSource: String = #function, flowLine: Int = #line, stopSpeechHandler:(()->Void)? = nil) {
        #if DEBUG
        print("[IrodoriFlow] playback.stop source=\(flowSource) line=\(flowLine) stopAudioSession=\(stopAudioSession) \(speaker.irodoriFlowPlaybackState)")
        #endif
        exhaustionAnnouncement.invalidate()
        speaker.StopSpeech(stopSpeechHandler: stopSpeechHandler)
        announceSpeaker.StopAnnounce()
        dummySoundLooper.stopPlay()
        stopMaxSpeechInSecTimer()
        BehaviorLogger.AddLog(description: "StopSpeech()", data: [
            "page" : RealmStoryBulk.StoryIDToChapterNumber(storyID: self.storyID),
            "novelUrl" : RealmStoryBulk.StoryIDToNovelID(storyID: self.storyID),
            "location" : self.speaker.currentLocation,
        ])
        #if !os(watchOS)
        DispatchQueue.main.async {AppIdleTimerCoordinator.shared.set(false,owner:"speech-playback")}
        // 読み上げに追従して自動で走っていた生成も止める
        //(利用者が明示的に始めた生成は、読み上げを止めても続ける)。
        VoicevoxCacheAutoGeneration.shared.playbackDidStop()
        #endif
        if stopAudioSession {
            self.StopAudioSession()
        }
        // 自分に通知されてしまうと readLocation がさらに上書きされてしまう。
        if let story = RealmStoryBulk.SearchStoryWith(realm: realm, storyID: self.storyID) {
            let newLocation = self.speaker.currentLocation
            if story.readLocation(realm: realm) != newLocation {
                self.speaker.SetSpeechLocation(location: newLocation)
                NiftyUtility.DispatchSyncMainQueue {
                    RealmUtil.Write(withoutNotifying: [self.bookmarkObserverToken]) { (realm) in
                        story.SetCurrentReadLocationWith(realm: realm, location: newLocation)
                    }
                }
            }
        }
        if var info = MPNowPlayingInfoCenter.default().nowPlayingInfo {
            info[MPNowPlayingInfoPropertyPlaybackRate] = 0.0
            MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        }
        self.willSpeakRange(range: NSMakeRange(self.speaker.currentLocation, 0))
        for case let delegate as StorySpeakerDeletgate in self.delegateArray.allObjects {
            delegate.storySpeakerStopSpeechEvent(storyID: self.storyID)
        }
    }
    
    func SkipForward(realm: Realm, length:Int, completion: @escaping (()->Void)) {
        DispatchQueue.main.async {
            guard let story = RealmStoryBulk.SearchStoryWith(realm: realm, storyID: self.storyID) else {
                return
            }
            let readingPoint = self.speaker.currentLocation
            let nextReadingPoint = readingPoint + length
            let contentLength = story.content.unicodeScalars.count
            if nextReadingPoint > contentLength {
                self.LoadNextChapter(realm: realm) { (result) in
                    // この completion は SetStoryAsync のバックグラウンドキューから呼ばれることがある。
                    // bookmarkObserverToken はメインスレッドの Realm のものなので、
                    // 別スレッドの Realm で withoutNotifying に渡すと
                    // "Incorrect Realm: only notifications for the Realm being modified can be skipped"
                    // で落ちる。StopSpeech と同様にメインキューに移ってから書き込む。
                    NiftyUtility.DispatchSyncMainQueue {
                        RealmUtil.RealmBlock { realm in
                            if result == true, story.readLocation(realm: realm) != contentLength {
                                RealmUtil.WriteWith(realm: realm, withoutNotifying: [self.bookmarkObserverToken]) { (realm) in
                                    story.SetCurrentReadLocationWith(realm: realm, location: contentLength)
                                }
                            }
                            completion()
                        }
                    }
                }
            }else{
                self.speaker.SetSpeechLocation(location: nextReadingPoint)
                let newLocation = self.speaker.currentLocation
                if story.readLocation(realm: realm) != newLocation {
                    RealmUtil.WriteWith(realm: realm, withoutNotifying: [self.bookmarkObserverToken]) { (realm) in
                        story.SetCurrentReadLocationWith(realm: realm, location: newLocation)
                    }
                }
                completion()
            }
        }
    }
    func SkipBackward(realm: Realm, length:Int, completion: @escaping (()->Void)){
        let readingPoint = self.speaker.currentLocation
        if readingPoint >= length {
            self.speaker.SetSpeechLocation(location: readingPoint - length)
            DispatchQueue.main.async {
                if let story = RealmStoryBulk.SearchStoryWith(realm: realm, storyID: self.storyID) {
                    let newLocation = self.speaker.currentLocation
                    if story.readLocation(realm: realm) != newLocation {
                        RealmUtil.WriteWith(realm: realm, withoutNotifying: [self.bookmarkObserverToken]) { (realm) in
                            story.SetCurrentReadLocationWith(realm: realm, location: newLocation)
                        }
                    }
                }
                completion()
            }
            return
        }
        var targetLength = length - readingPoint
        var targetStory:Story? = nil
        DispatchQueue.main.async {
            targetStory = self.SearchPreviousChapterWith(realm: realm, storyID: self.storyID)
            while let story = targetStory {
                let contentLength = story.content.unicodeScalars.count
                if targetLength <= contentLength {
                    let newLocation = contentLength - targetLength
                    if story.readLocation(realm: realm) != newLocation {
                        RealmUtil.WriteWith(realm: realm, withoutNotifying: [self.bookmarkObserverToken]) { (realm) in
                            story.SetCurrentReadLocationWith(realm: realm, location: newLocation)
                        }
                    }
                    self.ringPageTurningSound()
                    self.SetStory(story: story, withUpdateReadDate: true) { (story) in
                        completion()
                    }
                    return
                }
                targetStory = self.SearchPreviousChapterWith(realm: realm, storyID: story.storyID)
                targetLength -= contentLength
            }
            // 抜けてきたということは先頭まで行ってしまった。
            if let firstStory = RealmStoryBulk.SearchStoryWith(realm: realm, storyID: RealmStoryBulk.CreateUniqueID(novelID: RealmStoryBulk.StoryIDToNovelID(storyID: self.storyID), chapterNumber: 1)) {
                if firstStory.readLocation(realm: realm) != 0 {
                    RealmUtil.WriteWith(realm: realm, withoutNotifying: [self.bookmarkObserverToken]) { (realm) in
                        firstStory.SetCurrentReadLocationWith(realm: realm, location: 0)
                    }
                }
                if firstStory.storyID != self.storyID {
                    self.ringPageTurningSound()
                }
                self.SetStory(story: firstStory, withUpdateReadDate: true) { (story) in
                    completion()
                }
                return
            }
            completion()
        }
    }
    
    func SearchNextChapterWith(realm:Realm, storyID:String, isEnd:Bool = false) -> Story? {
        let novelID = RealmStoryBulk.StoryIDToNovelID(storyID: storyID)
        let nextChapterNumber = RealmStoryBulk.StoryIDToChapterNumber(storyID: storyID) + 1
        let nextStory = RealmStoryBulk.SearchStoryWith(realm: realm, novelID: novelID, chapterNumber: nextChapterNumber)
        if isEnd == false, let nextStory = nextStory, nextStory.chapterNumber != nextChapterNumber {
            let chapterNumberArrayString = RealmStoryBulk.GetAllChapterNumberFor(realm: realm, novelID: novelID).description
            AppInformationLogger.AddLog(message: "次の章を検索したところ、次の章ではない物が出てきました。リカバリを試みます。", appendix: [
                "現在の StoryID": self.storyID,
                "取得された章の StoryID": nextStory.storyID,
                "全ての章の chapterNumber": chapterNumberArrayString,
            ], isForDebug: true)
            NovelSpeakerUtility.CleanInvalidStory(novelID: RealmStoryBulk.StoryIDToNovelID(storyID: storyID))
            return SearchNextChapterWith(realm: realm, storyID: storyID, isEnd: true)
        }
        return nextStory
    }

    func LoadNextChapter(realm: Realm, completion: ((Bool)->Void)? = nil){
        DispatchQueue.main.async {
            if let nextStory = self.SearchNextChapterWith(realm: realm, storyID: self.storyID) {
                if nextStory.readLocation(realm: realm) != 0 {
                    RealmUtil.WriteWith(realm: realm, withoutNotifying: [self.bookmarkObserverToken]) { (realm) in
                        nextStory.SetCurrentReadLocationWith(realm: realm, location: 0)
                    }
                }
                self.ringPageTurningSound()
                self.SetStory(story: nextStory, withUpdateReadDate: true) { (story) in
                    completion?(true)
                }
            }else{
                completion?(false)
            }
        }
    }

    func SearchPreviousChapterWith(realm: Realm, storyID:String) -> Story? {
        let previousChapterNumber = RealmStoryBulk.StoryIDToChapterNumber(storyID: storyID) - 1
        if previousChapterNumber <= 0 {
            return nil
        }
        let novelID = RealmStoryBulk.StoryIDToNovelID(storyID: storyID)
        return RealmStoryBulk.SearchStoryWith(realm: realm, storyID: RealmStoryBulk.CreateUniqueID(novelID: novelID, chapterNumber: previousChapterNumber))
    }
    func LoadPreviousChapter(realm: Realm, moveReadingPointToLast:Bool = false, completion: ((Bool)->Void)? = nil){
        DispatchQueue.main.async {
            if let previousStory = self.SearchPreviousChapterWith(realm: realm, storyID: self.storyID) {
                if moveReadingPointToLast == false || previousStory.content.count <= 2, previousStory.readLocation(realm: realm) != 0 {
                    RealmUtil.WriteWith(realm: realm, withoutNotifying: [self.bookmarkObserverToken]) { (realm) in
                        previousStory.SetCurrentReadLocationWith(realm: realm, location: 0)
                    }
                }else if moveReadingPointToLast {
                    RealmUtil.WriteWith(realm: realm, withoutNotifying: [self.bookmarkObserverToken]) { (realm) in
                        previousStory.SetCurrentReadLocationWith(realm: realm, location: max(0, previousStory.content.count - 2))
                    }
                }
                self.ringPageTurningSound()
                self.SetStory(story: previousStory, withUpdateReadDate: true) { (story) in
                    completion?(true)
                }
            }else{
                completion?(false)
            }
        }
    }

    /// ページめくりの音を鳴らす場合はtrueを返します
    @discardableResult
    func ringPageTurningSound() -> Bool {
        return RealmUtil.RealmBlock { (realm) -> Bool in
            guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm), globalState.isPageTurningSoundEnabled == true else { return false }
            self.pageTurningSoundPlayer.startPlay()
            return true
        }
    }
    
    func startMaxSpeechInSecTimer(realm: Realm) {
        guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm) else { return }
        stopMaxSpeechInSecTimer()
        self.isMaxSpeechTimeExceeded = false
        self.maxSpeechInSecTimer = Timer.scheduledTimer(withTimeInterval: TimeInterval(integerLiteral:     Int64(globalState.maxSpeechTimeInSec)), repeats: false) { (timer) in
            self.isMaxSpeechTimeExceeded = true
            if self.speaker.isPausedBySynthesizerState == true || self.speaker.isSpeakingBySynthesizerState == false {
                // 既に発話が停止している場合はわざわざアナウンスはしません。
                // けれども、Pause しているだけの場合は Stop を明示的に呼ばないとおかしなことになるはずなので
                // StopSpeech() は呼び出します
                self.StopSpeech(realm: realm, stopAudioSession:true)
                return
            }
            self.StopSpeech(realm: realm, stopAudioSession:false)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: {
                self.AnnounceSpeech(text: NSLocalizedString("GlobalDataSingleton_AnnounceStopedByTimer", comment: "最大連続再生時間を超えたので、読み上げを停止します。")) {
                    self.StopAudioSession()
                }
            })
        }
    }
    func stopMaxSpeechInSecTimer() {
        if let timer = self.maxSpeechInSecTimer, timer.isValid {
            timer.invalidate()
        }
        self.maxSpeechInSecTimer = nil
    }
    
    func updatePlayngInfo(realm: Realm, story:Story) {
        let titleName:String
        let writer:String
        if let novel = story.ownerNovel(realm: realm) {
            let lastChapterNumber:Int
            if let n = novel.lastChapterNumber {
                lastChapterNumber = n
            }else{
                lastChapterNumber = 0
            }
            titleName = "\(novel.title) (\(story.chapterNumber)/\(lastChapterNumber))"
            writer = novel.writer
        }else{
            titleName = NSLocalizedString("GlobalDataSingleton_NoPlaing", comment: "再生していません")
            writer = "-"
        }
        var songInfo:[String:Any] = [
            MPMediaItemPropertyTitle: titleName,
            MPMediaItemPropertyArtist: writer
        ]
        if let globalState = RealmGlobalState.GetInstanceWith(realm: realm), globalState.isPlaybackDurationEnabled == true, let speakerSetting = globalState.defaultSpeakerWith(realm: realm) {
            let textLength = story.content.unicodeScalars.count
            let duration = GuessSpeakDuration(textLength: textLength, speechConfig: speakerSetting)
            let position = GuessSpeakDuration(textLength: story.readLocation(realm: realm), speechConfig: speakerSetting)
            songInfo[MPMediaItemPropertyPlaybackDuration] = duration
            songInfo[MPNowPlayingInfoPropertyElapsedPlaybackTime] = position
            songInfo[MPNowPlayingInfoPropertyPlaybackRate] = 1.0
        }
        if let image = UIImage.init(named: "NovelSpeakerIcon-color-1024x1024.png") {
            let artWork = MPMediaItemArtwork.init(boundsSize: image.size) { (size) -> UIImage in
                return image.resize(newSize: size)
            }
            songInfo[MPMediaItemPropertyArtwork] = artWork
        }
        
        MPNowPlayingInfoCenter.default().nowPlayingInfo = songInfo
    }
    
    func GuessSpeakDuration(textLength:Int, speechConfig:RealmSpeakerSetting?) -> Float {
        guard let speechConfig = speechConfig else { return 0.0 }
        let charCount = self.SpeechRateToCharCountInSecond(rate: speechConfig.rate, type: speechConfig.type)
        return Float(textLength) / charCount;
    }

    func GuessSpeakLocationFromDulation(dulation:Float, speechConfig:RealmSpeakerSetting) -> Int {
        let rate = speechConfig.rate
        let charCount = self.SpeechRateToCharCountInSecond(rate: rate, type: speechConfig.type)
        return Int(dulation * charCount)
    }

    // VOICEVOX(等速で合成し再生速度は AVAudioUnitTimePitch 側で変える方式)の
    // 等速(1倍)での「1秒あたり文字数」の目安。句読点込みの一般的な日本語文で実測した値
    //(短文や句読点比率で 5.3〜7.1 に振れるが、長めの実文章は概ね 6.4〜6.8)。
    // 生の文字数(句読点・改行を含む)にそのまま掛けて概算する前提の値なので、別途の重み付けは不要。
    private static let voicevoxCharsPerSecondAt1x: Float = 6.5

    func SpeechRateToCharCountInSecond(rate:Float, type:String) -> Float {
        if IrodoriConfiguration.isBufferedEngine(type) {
            // VOICEVOX は常に等速(1倍)で合成し、再生速度は再生側で rate/DefaultRate 倍に変える。
            // よって1秒あたり文字数 = (1倍での実測値) × (rate / DefaultRate)。
            // AVSpeechSynthesizer の rate は速度が線形には変わらない(下記の経験式が要る)ため、
            // VOICEVOX には当てはめられない。エンジンごとに別式にする。
            let playbackRateMultiplier = type == "IRODORI" ? IrodoriPlaybackRate.multiplier(from: rate) : rate / AVSpeechUtteranceDefaultSpeechRate
            return Self.voicevoxCharsPerSecondAt1x * max(0.01, playbackRateMultiplier)
        }
        let rateNormalized = (rate - AVSpeechUtteranceMinimumSpeechRate) / (AVSpeechUtteranceMaximumSpeechRate - AVSpeechUtteranceMinimumSpeechRate);

        // 下に膨らんでる感じの補正をかける
        let rateCurved = powf(rateNormalized, 2.8);
        //NSLog(@"rateNormalized: %f -> %f", rateNormalized, rateCurved);
        // XXXX: ここ書かれている謎の値は
        // 単に rate を AVSpeechUtteranceMinimumSpeechRate(0.0) にした時と
        // AVSpeechUtteranceMaximumSpeechRate(1.0) にした時のそれぞれである程度の文字数を読み上げさせてみて、時間を測って出した値なのでまぁぶっちゃけ駄目。
        let charCount = rateCurved * 20.72 + 2.96;
        return charCount
    }
    
    func EnableMPRemoteCommandCenterEvents() {
        let commandCenter = MPRemoteCommandCenter.shared()
        commandCenter.togglePlayPauseCommand.addTarget(self, action: #selector(togglePlayPauseEvent(_:)))
        commandCenter.togglePlayPauseCommand.isEnabled = true
        commandCenter.playCommand.addTarget(self, action: #selector(playEvent(_:)))
        commandCenter.playCommand.isEnabled = true
        commandCenter.pauseCommand.addTarget(self, action: #selector(stopEvent(_:)))
        commandCenter.pauseCommand.isEnabled = true
        commandCenter.stopCommand.addTarget(self, action: #selector(stopEvent(_:)))
        commandCenter.stopCommand.isEnabled = true
        commandCenter.nextTrackCommand.addTarget(self, action: #selector(nextTrackEvent(_:)))
        commandCenter.nextTrackCommand.isEnabled = true
        commandCenter.previousTrackCommand.addTarget(self, action: #selector(previousTrackEvent(_:)))
        commandCenter.previousTrackCommand.isEnabled = true
        commandCenter.seekForwardCommand.addTarget(self, action: #selector(seekForwardEvent(event:)))
        commandCenter.seekForwardCommand.isEnabled = true
        commandCenter.seekBackwardCommand.addTarget(self, action: #selector(seekBackwardEvent(event:)))
        commandCenter.seekBackwardCommand.isEnabled = true
        RealmUtil.RealmBlock { (realm) -> Void in
            if let globalState = RealmGlobalState.GetInstanceWith(realm: realm) {
                if globalState.isShortSkipEnabled {
                    commandCenter.skipForwardCommand.addTarget(self, action: #selector(skipForwardEvent(_:)))
                    commandCenter.skipForwardCommand.isEnabled = true
                    commandCenter.skipBackwardCommand.addTarget(self, action: #selector(skipBackwardEvent(_:)))
                    commandCenter.skipBackwardCommand.isEnabled = true
                }
                if globalState.isPlaybackDurationEnabled {
                    commandCenter.changePlaybackPositionCommand.addTarget(self, action: #selector(changePlaybackPositionEvent(event:)))
                    commandCenter.changePlaybackPositionCommand.isEnabled = true
                }
            }
        }
    }
    
    func DisableMPRemoteCommandCenterEvents() {
        let commandCenter = MPRemoteCommandCenter.shared()
        commandCenter.togglePlayPauseCommand.removeTarget(self)
        commandCenter.togglePlayPauseCommand.isEnabled = false
        commandCenter.playCommand.removeTarget(self)
        commandCenter.playCommand.isEnabled = false
        commandCenter.pauseCommand.removeTarget(self)
        commandCenter.pauseCommand.isEnabled = false
        commandCenter.stopCommand.removeTarget(self)
        commandCenter.stopCommand.isEnabled = false
        commandCenter.nextTrackCommand.removeTarget(self)
        commandCenter.nextTrackCommand.isEnabled = false
        commandCenter.previousTrackCommand.removeTarget(self)
        commandCenter.previousTrackCommand.isEnabled = false
        commandCenter.seekForwardCommand.removeTarget(self)
        commandCenter.seekForwardCommand.isEnabled = false
        commandCenter.seekBackwardCommand.removeTarget(self)
        commandCenter.seekBackwardCommand.isEnabled = false
        commandCenter.skipForwardCommand.removeTarget(self)
        commandCenter.skipForwardCommand.isEnabled = false
        commandCenter.skipBackwardCommand.removeTarget(self)
        commandCenter.skipBackwardCommand.isEnabled = false
        commandCenter.changePlaybackPositionCommand.removeTarget(self)
        commandCenter.changePlaybackPositionCommand.isEnabled = false
    }
    
    // MARK: MPCommandCenter commands
    @objc func playEvent(_ sendor:MPRemoteCommandCenter) -> MPRemoteCommandHandlerStatus {
        print("MPCommandCenter: playEvent")
        RealmUtil.RealmBlock { (realm) -> Void in
            StartSpeech(realm: realm, withMaxSpeechTimeReset: true, callerInfo: "コントロールセンターからの操作(再生).\(#function)", isNeedRepeatSpeech: isNeedRepeatSpeech)
        }
        return .success
    }
    @objc func stopEvent(_ sendor:MPRemoteCommandCenter) -> MPRemoteCommandHandlerStatus {
        print("MPCommandCenter: stopEvent")
        RealmUtil.RealmBlock { (realm) -> Void in
            StopSpeech(realm: realm, stopAudioSession: true)
        }
        return .success
    }
    @discardableResult
    func togglePlayPauseEvent() -> Bool {
        RealmUtil.RealmBlock { (realm) -> Void in
            if speaker.isSpeaking {
                StopSpeech(realm: realm, stopAudioSession: true)
            }else{
                StartSpeech(realm: realm, withMaxSpeechTimeReset: true, callerInfo: "再生・停止イベント.\(#function)", isNeedRepeatSpeech: isNeedRepeatSpeech)
            }
        }
        return true
    }
    @objc func togglePlayPauseEvent(_ sendor:MPRemoteCommandCenter) -> MPRemoteCommandHandlerStatus {
        print("MPCommandCenter: togglePlayPauseEvent")
        self.togglePlayPauseEvent()
        return .success
    }
    @discardableResult
    func nextTrackEvent() -> Bool {
        self.isSeeking = false
        RealmUtil.RealmBlock { (realm) -> Void in
            StopSpeech(realm: realm, stopAudioSession:false)
            LoadNextChapter(realm: realm) { (result) in
                if result == true {
                    RealmUtil.RealmBlock { realm in
                        self.StartSpeech(realm: realm, withMaxSpeechTimeReset: true, callerInfo: "次の章の読み上げ.\(#function)", isNeedRepeatSpeech: self.isNeedRepeatSpeech)
                    }
                }
            }
        }
        return true
    }
    @objc func nextTrackEvent(_ sendor:MPRemoteCommandCenter) -> MPRemoteCommandHandlerStatus {
        print("MPCommandCenter: nextTrackEvent")
        self.nextTrackEvent()
        return .success
    }
    @discardableResult
    func previousTrackEvent() -> Bool {
        self.isSeeking = false
        RealmUtil.RealmBlock { (realm) -> Void in
            StopSpeech(realm: realm, stopAudioSession:false)
            LoadPreviousChapter(realm: realm, completion: { (result) in
                if result == true {
                    RealmUtil.RealmBlock { realm in
                        self.StartSpeech(realm: realm, withMaxSpeechTimeReset: true, callerInfo: "前の章の読み上げ.\(#function)", isNeedRepeatSpeech: self.isNeedRepeatSpeech)
                    }
                }
            })
        }
        return true
    }
    @objc func previousTrackEvent(_ sendor:MPRemoteCommandCenter) -> MPRemoteCommandHandlerStatus {
        print("MPCommandCenter: previousTrackEvent")
        self.previousTrackEvent()
        return .success
    }
    var skipForwardCount = 0
    var isNowSkipping = false
    @discardableResult
    func skipForwardEvent() -> Bool {
        skipForwardCount += 100
        if isNowSkipping == true { return true }
        NiftyUtility.DispatchSyncMainQueue {
            RealmUtil.RealmBlock { (realm) -> Void in
               self.StopSpeech(realm: realm, stopAudioSession:false) {
                    let count = self.skipForwardCount
                    self.skipForwardCount = 0
                    self.isNowSkipping = true
                    self.SkipForward(realm: realm, length: count) {
                        self.isNowSkipping = false
                        self.StartSpeech(realm: realm, withMaxSpeechTimeReset: true, callerInfo: "早送り(単発呼び出し).\(#function)", isNeedRepeatSpeech: self.isNeedRepeatSpeech)
                    }
                }
            }
        }
        return true
    }
    @objc func skipForwardEvent(_ sendor:MPRemoteCommandCenter) -> MPRemoteCommandHandlerStatus {
        print("MPCommandCenter: skipForwardEvent")
        
        return self.skipForwardEvent() ? .success : .commandFailed
    }
    @discardableResult
    func skipBackwardEvent() -> Bool {
        skipForwardCount += 100
        if isNowSkipping == true { return true }
        NiftyUtility.DispatchSyncMainQueue {
            RealmUtil.RealmBlock { (realm) -> Void in
                self.StopSpeech(realm: realm, stopAudioSession:false) {
                    let count = self.skipForwardCount
                    self.skipForwardCount = 0
                    self.SkipBackward(realm: realm, length: count) {
                        RealmUtil.RealmBlock { realm in
                            self.isNowSkipping = false
                            self.StartSpeech(realm: realm, withMaxSpeechTimeReset: true, callerInfo: "巻き戻し(単発呼び出し).\(#function)", isNeedRepeatSpeech: self.isNeedRepeatSpeech)
                        }
                    }
                }
            }
        }
        return true
    }
    @objc func skipBackwardEvent(_ sendor:MPRemoteCommandCenter) -> MPRemoteCommandHandlerStatus {
        print("MPCommandCenter: skipBackwardEvent")
        return self.skipBackwardEvent() ? .success : .commandFailed
    }
    
    var isSeeking = false
    func seekForwardInterval(){
        NiftyUtility.DispatchSyncMainQueue {
            RealmUtil.RealmBlock { (realm) -> Void in
                self.StopSpeech(realm: realm, stopAudioSession:false) {
                    RealmUtil.RealmBlock { (realm) -> Void in
                        self.SkipForward(realm: realm, length: 50) {
                            NiftyUtility.DispatchSyncMainQueue {
                                self.StartSpeech(realm: realm, withMaxSpeechTimeReset: true, callerInfo: "早送り(連続呼び出し).\(#function)", isNeedRepeatSpeech: self.isNeedRepeatSpeech)
                            }
                            if self.isSeeking == false { return }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                                if self.isSeeking == false { return }
                                self.seekForwardInterval()
                            }
                        }
                    }
                }
            }
        }
    }
    @objc func seekForwardEvent(event:MPSeekCommandEvent?) -> MPRemoteCommandHandlerStatus {
        print("MPCommandCenter: seekForwardEvent")
        if event?.type == MPSeekCommandEventType.endSeeking {
            print("MPCommandCenter: seekForwardEvent endSeeking")
            self.isSeeking = false
        }
        if event?.type == MPSeekCommandEventType.beginSeeking {
            self.isSeeking = true
            self.seekForwardInterval()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                self.AnnounceSpeech(text: NSLocalizedString("SpeechViewController_AnnounceSeekForward", comment: "早送り"))
            }
        }
        return .success
    }
    
    func seekBackwardInterval(){
        NiftyUtility.DispatchSyncMainQueue {
            RealmUtil.RealmBlock { (realm) -> Void in
                self.StopSpeech(realm: realm, stopAudioSession:false) {
                    RealmUtil.RealmBlock { (realm) -> Void in
                        self.SkipBackward(realm: realm, length: 60) {
                            NiftyUtility.DispatchSyncMainQueue {
                                RealmUtil.RealmBlock { realm in
                                    self.StartSpeech(realm: realm, withMaxSpeechTimeReset: true, callerInfo: "巻き戻し(連続呼び出し).\(#function)", isNeedRepeatSpeech: self.isNeedRepeatSpeech)
                                }
                            }
                            if self.isSeeking == false { return }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                                if self.isSeeking == false { return }
                                self.seekBackwardInterval()
                            }
                        }
                    }
                }
            }
        }
    }
    @objc func seekBackwardEvent(event:MPSeekCommandEvent?) -> MPRemoteCommandHandlerStatus {
        print("MPCommandCenter: seekBackwardEvent")
        if event?.type == MPSeekCommandEventType.endSeeking {
            self.isSeeking = false
        }
        if event?.type == MPSeekCommandEventType.beginSeeking {
            self.isSeeking = true
            self.seekBackwardInterval()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                self.AnnounceSpeech(text: NSLocalizedString("SpeechViewController_AnnounceSeekBackward", comment: "巻き戻し"))
            }
        }
        return .success
    }
    // シーク(changePlaybackPosition 等)の連打/連続ドラッグ対策。
    // 連打のたびに synth を止めて即 speak し直すと、premium/enhanced 音声が起動しきる前に次の操作が来て
    // 「発話中(isSpeaking=true)の synth に再度 speak」が起き、AVAudioBuffer が壊れて(mDataByteSize 0)
    // synth が永久固着する(発話バグの根本原因)。そこで再生再開を1回にまとめる(デバウンス):
    // 直前の予約をキャンセルし、操作が落ち着いて一定時間経ってから一度だけ StartSpeech する。
    private var seekRestartWorkItem: DispatchWorkItem?
    func scheduleSpeechRestartAfterSeek(callerInfo: String) {
        let session = speaker.speechBlockArray.contains(where: { $0.type == "VOICEVOX" })
            ? speaker.speaker.voicevoxSynthesisSession : nil
        seekRestartWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            if let session = session, !VoicevoxCore.shared.isSynthesisSessionCurrent(session) { return }
            RealmUtil.RealmBlock { (realm) -> Void in
                self.StartSpeech(realm: realm, withMaxSpeechTimeReset: true, callerInfo: callerInfo, isNeedRepeatSpeech: self.isNeedRepeatSpeech)
            }
        }
        seekRestartWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    @objc func changePlaybackPositionEvent(event:MPChangePlaybackPositionCommandEvent?) -> MPRemoteCommandHandlerStatus {
        return RealmUtil.RealmBlock { (realm) -> MPRemoteCommandHandlerStatus in
            guard let event = event, let defaultSpeakerSetting = RealmGlobalState.GetInstanceWith(realm: realm)?.defaultSpeakerWith(realm: realm), let story = RealmStoryBulk.SearchStoryWith(realm: realm, storyID: self.storyID) else {
                return MPRemoteCommandHandlerStatus.commandFailed
            }
            let contentLength = story.content.unicodeScalars.count
            
            print("MPChangePlaybackPositionCommandEvent in: \(event.positionTime)")
            var newLocation = self.GuessSpeakLocationFromDulation(dulation: Float(event.positionTime), speechConfig: defaultSpeakerSetting)
            let textLength = contentLength
            if newLocation > textLength {
                newLocation = textLength
            }
            if newLocation <= 0 {
                newLocation = 0
            }
            
            StopSpeech(realm: realm, stopAudioSession:false)
            NiftyUtility.DispatchSyncMainQueue {
                RealmUtil.RealmBlock { (realm) -> Void in
                    self.setReadLocationWith(realm: realm, location: newLocation)
                }
            }
            // 連打/連続ドラッグで「発話中の synth に再度 speak」→ AVAudioBuffer 破壊→固着 を防ぐため、
            // 即時再生せず操作が落ち着いてから一度だけ再生する(デバウンス)。
            scheduleSpeechRestartAfterSeek(callerInfo: "コントロールセンターからの操作(PlaybackPosition).\(#function)")
            return .success
        }
    }
    
    func GenerateSpeechTextFrom(displayTextRange:NSRange) -> String {
        if self.isNeedApplySpeechConfigs {
            RealmUtil.RealmBlock { (realm) -> Void in
                if let story = RealmStoryBulk.SearchStoryWith(realm: realm, storyID: self.storyID) {
                    self.ApplyStoryToSpeaker(story: story, withMoreSplitTargets: self.withMoreSplitTargets, moreSplitMinimumLetterCount: self.moreSplitMinimumLetterCount, readLocation: story.readLocation(realm: realm))
                    self.isNeedApplySpeechConfigs = false
                }
            }
        }
        return speaker.GenerateSpeechTextFrom(displayTextRange: displayTextRange)
    }

    // MARK: SpeakRangeProtocl implement
    func willSpeakRange(range:NSRange) {
        saveReadingPositionBreadcrumbIfBlockChanged()
        for case let delegate as StorySpeakerDeletgate in self.delegateArray.allObjects {
            delegate.storySpeakerUpdateReadingPoint(storyID: self.storyID, range: range)
        }
    }

    /// 最後に控えを置いた時のブロック番号。ブロックが変わった時だけ置き直す。
    private var lastBreadcrumbBlockIndex: Int = -1

    /// 読み上げ位置の控え(ReadingPositionBreadcrumb)を置く。
    ///
    /// **ブロックが変わった時だけ**置く。ブロック単位にしているのは、
    /// 事前生成音声がブロック単位で作られているため。ブロックの途中で止まると
    /// 再開時に必ず作り直しになるが、境界なら作ってある音声がそのまま使える。
    ///
    /// ここでは Realm を触らない(触ると iCloud 同期の通信がブロック毎に飛ぶ)。
    private func saveReadingPositionBreadcrumbIfBlockChanged() {
        let blockIndex = self.speaker.currentBlockIndex
        guard blockIndex != lastBreadcrumbBlockIndex else { return }
        lastBreadcrumbBlockIndex = blockIndex
        let storyID = self.storyID
        guard storyID.count > 0 else { return }
        ReadingPositionBreadcrumbStore.save(ReadingPositionBreadcrumb(
            novelID: RealmStoryBulk.StoryIDToNovelID(storyID: storyID),
            storyID: storyID,
            location: self.speaker.currentLocation,
            savedAt: Date()))
    }
    
    func interruptSpeakForIrodoriExhaustion(reason: String, eventID: UUID) {
        guard exhaustionAnnouncement.accept(eventID: eventID) != nil else { return }
        RealmUtil.RealmBlock { realm in
            self.StopSpeech(realm: realm, stopAudioSession: false)
            let token = self.exhaustionAnnouncement.generation
            StorySpeaker.ensureAudioSessionActiveForSpeechSynchronously()
            self.AnnounceSpeech(text: NSLocalizedString("IrodoriUI_ExhaustionAnnouncement", comment: "")) { [weak self] in
                guard let self, self.exhaustionAnnouncement.isCurrent(token), !self.isPlayng else { return }
                self.StopAudioSession()
            }
        }
    }

    func interruptSpeak(reason: String) {
        RealmUtil.RealmBlock { realm in
            IrodoriPlaybackMetrics.record(style: IrodoriConfiguration.styleID, values: [
                "event": "playback_exhausted", "reason": reason,
                "story_id": self.storyID, "location": self.speaker.currentLocation
            ])
            self.StopSpeech(realm: realm, stopAudioSession: true)
        }
    }

    func finishSpeak(isCancel: Bool, speechString: String) {
        let session = speaker.speechBlockArray.contains(where: { $0.type == "VOICEVOX" })
            ? speaker.speaker.voicevoxSynthesisSession : nil
        if let session = session, !VoicevoxCore.shared.isSynthesisSessionCurrent(session) {
            NiftyUtility.DispatchSyncMainQueue {
                RealmUtil.RealmBlock { realm in self.StopSpeech(realm: realm, stopAudioSession: false) }
            }
            return
        }
        // 次章への遅延再生等も、予約した時点の読み上げ世代に属する。
        func restartSpeechIfCurrent(realm: Realm, withMaxSpeechTimeReset: Bool,
                                    callerInfo: String?, isNeedRepeatSpeech: Bool) {
            if let session = session, !VoicevoxCore.shared.isSynthesisSessionCurrent(session) { return }
            self.StartSpeech(realm: realm, withMaxSpeechTimeReset: withMaxSpeechTimeReset,
                             callerInfo: callerInfo, isNeedRepeatSpeech: isNeedRepeatSpeech)
        }
        let nextStorySpeechWaitSecond = 0.5
        func AnnounceAndDoNext(realm:Realm, announceText: String, block: @escaping (()->Void)) {
            guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm), globalState.isAnnounceAtRepatSpeechTime == true else {
                block()
                return
            }
            self.AnnounceSpeech(text: announceText, completion: block)
        }
        
        /// 候補の小説の中から、本文が読める(消えていない)最初のものとその再生開始章を返す。
        /// 本文が消えている小説がお気に入り等に混ざっていても、そこで止まらず次の候補へ飛ばすための物
        func firstSpeechableNovelStory(realm:Realm, novelArray:[RealmNovel]) -> (novel:RealmNovel, story:Story)? {
            for novel in novelArray {
                guard let story = novel.m_readingChapterStoryID != "" ? RealmStoryBulk.SearchStoryWith(realm: realm, storyID: novel.m_readingChapterStoryID) : RealmStoryBulk.SearchStoryWith(realm: realm, novelID: novel.novelID, chapterNumber: 1),
                      story.content.count > 0 else { continue }
                return (novel, story)
            }
            return nil
        }

        func speechNextNovelWith(realm:Realm, title:String, story:Story) {
            self.StopSpeech(realm: realm, stopAudioSession:false)
            AnnounceAndDoNext(realm: realm, announceText: String(format: NSLocalizedString("StorySpeaker_SpeechStopedAndSpeechNextStory_Format", comment: "読み上げが最後に達したため、次に %@ を再生します。"), title)) {
                DispatchQueue.main.async {
                    self.ringPageTurningSound()
                    self.SetStory(story: story, withUpdateReadDate: true) { (story) in
                        DispatchQueue.main.asyncAfter(deadline: .now() + nextStorySpeechWaitSecond) {
                            RealmUtil.RealmBlock { (realm) -> Void in
                                restartSpeechIfCurrent(realm: realm, withMaxSpeechTimeReset: false, callerInfo: "次の(別の)小説の読み上げを開始(「再生が末尾に達した時の動作」が 別の小説を再生 する設定になっている).\(#function)", isNeedRepeatSpeech: self.isNeedRepeatSpeech)
                            }
                        }
                    }
                }
            }
        }
        
        NiftyUtility.DispatchSyncMainQueue {
            RealmUtil.RealmBlock { (realm) -> Void in
                let currentLocation = self.speaker.currentLocation
                if let story = RealmStoryBulk.SearchStoryWith(realm: realm, storyID: self.storyID), story.content.unicodeScalars.count > (currentLocation+3) {
                    DispatchQueue.main.async {
                        RealmUtil.RealmBlock { realm in
                            restartSpeechIfCurrent(
                                realm: realm,
                                withMaxSpeechTimeReset: false,
                                callerInfo: "finishSpeak が発生したけれどそのページの最後まで読み上げていないようなので再度再生を開始します。",
                                isNeedRepeatSpeech: self.isNeedRepeatSpeech
                            )
                        }
                    }
                    return
                }
                let globalState = RealmGlobalState.GetInstanceWith(realm: realm)
                let repeatSpeechType = globalState?.repeatSpeechType
                if self.isNeedRepeatSpeech, let repeatSpeechType = repeatSpeechType, repeatSpeechType == .RewindToThisStory {
                    self.setReadLocationWith(realm: realm, location: 0)
                    restartSpeechIfCurrent(realm: realm, withMaxSpeechTimeReset: false, callerInfo: "同じ章を再生(「再生が末尾に達した時の動作」が「現在の章を再生し直す」になっている).\(#function)", isNeedRepeatSpeech: self.isNeedRepeatSpeech)
                    return
                }
                self.setReadLocationWith(realm: realm, location: self.speaker.currentLocation)

                if self.isNeedRepeatSpeech, let nextStory = self.SearchNextChapterWith(realm: realm, storyID: self.storyID) {
                    self.ringPageTurningSound()
                    if nextStory.readLocation(realm: realm) != 0 {
                        RealmUtil.WriteWith(realm: realm, withoutNotifying: [self.bookmarkObserverToken]) { (realm) in
                            nextStory.SetCurrentReadLocationWith(realm: realm, location: 0)
                        }
                    }
                    let playbackToken = self.exhaustionAnnouncement.generation
                    let nextStoryID = nextStory.storyID
                    let continuingSession = !isCancel && self.speaker.speechBlockArray.contains(where: { $0.type == "IRODORI" })
                        ? self.speaker.speaker.voicevoxSynthesisSession : nil
                    self.SetStory(story: nextStory, withUpdateReadDate: true, completion: { (story) in
                        DispatchQueue.main.asyncAfter(deadline: .now() + nextStorySpeechWaitSecond) {
                            guard self.exhaustionAnnouncement.isCurrent(playbackToken), self.storyID == nextStoryID, !self.isPlayng,
                                  session.map({ VoicevoxCore.shared.isSynthesisSessionCurrent($0) }) ?? true else { return }
                            RealmUtil.RealmBlock { realm in
                                self.StartSpeech(realm: realm, withMaxSpeechTimeReset: false, callerInfo: "次の章へ移行.\(#function)",
                                    isNeedRepeatSpeech: self.isNeedRepeatSpeech, continuingSession: continuingSession)
                            }
                        }
                    })
                }else{
                    let novelID = RealmStoryBulk.StoryIDToNovelID(storyID: self.storyID)
                    if self.isNeedRepeatSpeech, let repeatSpeechType = repeatSpeechType {
                        if globalState?.repeatSpeechLoopType == .noCheckReadingPoint && NovelSpeakerUtility.GetAllRepeatSpeechLoopTargetRepeatSpeechType().contains(repeatSpeechType) {
                            func runNextSpeechLoop(novelIDArray:[String]) -> Bool {
                                guard let currentIndex = novelIDArray.firstIndex(of: novelID) else { return false }
                                // 本文が消えている小説が混ざっていても止まらないよう、本文が読める小説まで順に飛ばす
                                for offset in 1...novelIDArray.count {
                                    guard let nextNovel = RealmNovel.SearchNovelWith(realm: realm, novelID: novelIDArray[(currentIndex + offset) % novelIDArray.count]),
                                          let firstStory = nextNovel.firstChapterWith(realm: realm),
                                          firstStory.content.count > 0 else { continue }
                                    RealmUtil.WriteWith(realm: realm) { (realm) in
                                        firstStory.SetCurrentReadLocationWith(realm: realm, location: 0)
                                    }
                                    speechNextNovelWith(realm: realm, title: nextNovel.title, story: firstStory)
                                    return true
                                }
                                return false
                            }
                            if repeatSpeechType == .GoToNextLikeNovel
                               , let novelLikeOrder = RealmGlobalState.GetInstanceWith(realm: realm)?.novelLikeOrder, runNextSpeechLoop(novelIDArray: Array(novelLikeOrder)) {
                                return
                            }else if repeatSpeechType == .GoToNextSameFolderdNovel, let folderArray = RealmNovelTag.SearchWith(realm: realm, novelID: novelID, type: RealmNovelTag.TagType.Folder) {
                                for folder in folderArray {
                                    if runNextSpeechLoop(novelIDArray: Array(folder.targetNovelIDArray)) {
                                        return
                                    }
                                }
                                // 所属フォルダのどれにも次の小説が見つからなければ下の「読み上げが最後に達しました」へ
                            }else if repeatSpeechType == .GoToNextSelectedFolderdNovel, let nextFolderName = self.targetFolderNameForGoToNextSelectedFolderdNovel, let nextNovelIDArray = RealmNovelTag.SearchWith(realm: realm, name: nextFolderName, type: RealmNovelTag.TagType.Folder)?.targetNovelIDArray, runNextSpeechLoop(novelIDArray: Array(nextNovelIDArray)) {
                                return
                            }else if repeatSpeechType == .GoToNextSameWriterNovel, let currentNovel = RealmNovel.SearchNovelWith(realm: realm, novelID: novelID),
                                     let nextNovelIDArray = RealmNovel.GetAllObjectsWith(realm: realm)?.sorted(by: { $0.title < $1.title })
                                        .filter({$0.writer == currentNovel.writer}).map({$0.novelID}), runNextSpeechLoop(novelIDArray: Array(nextNovelIDArray)) {
                                return
                            }else if repeatSpeechType == .GoToNextSameWebsiteNovel, let currentNovel = RealmNovel.SearchNovelWith(realm: realm, novelID: novelID), let currentWebSite = currentNovel.type == .UserCreated ? "" : URL(string: novelID)?.host,
                                     let nextNovelIDArray = RealmNovel.GetAllObjectsWith(realm: realm)?.sorted(by: { $0.title < $1.title })
                                        .filter({
                                            guard let webSite = $0.type == .UserCreated ? "" : URL(string: $0.novelID)?.host else { return false }
                                            return webSite == currentWebSite
                                        }).map({$0.novelID}), runNextSpeechLoop(novelIDArray: Array(nextNovelIDArray)) {
                                return
                            }
                            self.StopSpeech(realm: realm, stopAudioSession: false)
                            self.AnnounceSpeech(text: NSLocalizedString("SpeechViewController_SpeechStopedByEnd", comment: "読み上げが最後に達しました。")) {
                                self.StopAudioSession()
                            }
                            return
                        }
                        if repeatSpeechType == .RewindToFirstStory {
                            if let firstStory = RealmStoryBulk.SearchStoryWith(realm: realm, storyID: RealmStoryBulk.CreateUniqueID(novelID: novelID, chapterNumber: 1)) {
                                // 何故か self.SetStory() した後に
                                // self.readLocation = 0
                                // とした場合はうまく反映されないぽいので
                                // SetStory()する前に読み上げ位置を最初に戻します。
                                RealmUtil.WriteWith(realm: realm) { (realm) in
                                    firstStory.SetCurrentReadLocationWith(realm: realm, location: 0)
                                }
                                AnnounceAndDoNext(realm: realm, announceText: NSLocalizedString("StorySpeaker_SpeechStopedAndRewindFirstStory", comment: "読み上げが最後に達したため、最初の章に戻って再生を繰り返します。")) {
                                    DispatchQueue.main.async {
                                        self.ringPageTurningSound()
                                        self.SetStory(story: firstStory, withUpdateReadDate: true) { (story) in
                                            DispatchQueue.main.asyncAfter(deadline: .now() + nextStorySpeechWaitSecond) {
                                                RealmUtil.RealmBlock { (realm) -> Void in
                                                    restartSpeechIfCurrent(realm: realm, withMaxSpeechTimeReset: false, callerInfo: "最初の章から再生をやりなおす(「再生が末尾に達した時の動作」が「最初の章から再生し直す」になっている).\(#function)", isNeedRepeatSpeech: self.isNeedRepeatSpeech)
                                                }
                                            }
                                        }
                                    }
                                }
                                return
                            }
                        }else if repeatSpeechType == .GoToNextLikeNovel,
                             let novelLikeOrder = RealmGlobalState.GetInstanceWith(realm: realm)?.novelLikeOrder,
                             let filterdNovelArray = RealmNovel.GetAllObjectsWith(realm: realm)?.sorted(by: {novelLikeOrder.index(of: $0.novelID) ?? 0 < novelLikeOrder.index(of: $1.novelID) ?? 0})
                             .filter({novelLikeOrder.contains($0.novelID) && $0.novelID != novelID && ((($0.m_readingChapterReadingPoint + 5) < $0.m_readingChapterContentCount) || $0.m_readingChapterStoryID != $0.m_lastChapterStoryID)}),
                             let next = firstSpeechableNovelStory(realm: realm, novelArray: filterdNovelArray) {
                            speechNextNovelWith(realm: realm, title: next.novel.title, story: next.story)
                            return
                        }else if repeatSpeechType == .GoToNextSameFolderdNovel, let folderArray = RealmNovelTag.SearchWith(realm: realm, novelID: novelID, type: RealmNovelTag.TagType.Folder) {
                            for folder in folderArray {
                                if let novelDictionary = RealmNovel.SearchNovelWith(realm: realm, novelIDArray: Array(folder.targetNovelIDArray))?.filter({ (novel) in
                                    if novel.novelID == novelID { return false }
                                    if novel.m_readingChapterStoryID != novel.m_lastChapterStoryID { return true }
                                    if novel.m_readingChapterReadingPoint + 5 >= novel.m_readingChapterContentCount { return false }
                                    return true
                                }).reduce([:] as [String:RealmNovel], { (result, novel) -> [String:RealmNovel] in
                                    var result = result
                                    result[novel.novelID] = novel
                                    return result
                                }) {
                                    for novelID in folder.targetNovelIDArray {
                                        guard let novel = novelDictionary[novelID], let story = novel.m_readingChapterStoryID != "" ? RealmStoryBulk.SearchStoryWith(realm: realm, storyID: novel.m_readingChapterStoryID) : RealmStoryBulk.SearchStoryWith(realm: realm, novelID: novel.novelID, chapterNumber: 1) else { continue }
                                        speechNextNovelWith(realm: realm, title: novel.title, story: story)
                                        return
                                    }
                                }
                            }
                        }else if repeatSpeechType == .GoToNextSelectedFolderdNovel, let targetFolderName = self.targetFolderNameForGoToNextSelectedFolderdNovel, let folder = RealmNovelTag.SearchWith(realm: realm, name: targetFolderName, type: RealmNovelTag.TagType.Folder) {
                            if let novelDictionary = RealmNovel.SearchNovelWith(realm: realm, novelIDArray: Array(folder.targetNovelIDArray))?.filter({ (novel) in
                                if novel.novelID == novelID { return false }
                                if novel.m_readingChapterStoryID != novel.m_lastChapterStoryID { return true }
                                if novel.m_readingChapterReadingPoint + 5 >= novel.m_readingChapterContentCount { return false }
                                return true
                            }).reduce([:] as [String:RealmNovel], { (result, novel) -> [String:RealmNovel] in
                                var result = result
                                result[novel.novelID] = novel
                                return result
                            }) {
                                for novelID in folder.targetNovelIDArray {
                                    guard let novel = novelDictionary[novelID], let story = novel.m_readingChapterStoryID != "" ? RealmStoryBulk.SearchStoryWith(realm: realm, storyID: novel.m_readingChapterStoryID) : RealmStoryBulk.SearchStoryWith(realm: realm, novelID: novel.novelID, chapterNumber: 1) else { continue }
                                    speechNextNovelWith(realm: realm, title: novel.title, story: story)
                                    return
                                }
                            }
                        }else if repeatSpeechType == .GoToNextSameWriterNovel, let currentNovel = RealmNovel.SearchNovelWith(realm: realm, novelID: novelID),
                                 let filterdNovelArray = RealmNovel.GetAllObjectsWith(realm: realm)?.sorted(by: { $0.title < $1.title })
                                    .filter({$0.novelID != novelID && $0.writer == currentNovel.writer && ((($0.m_readingChapterReadingPoint + 5) < $0.m_readingChapterContentCount) || $0.m_readingChapterStoryID != $0.m_lastChapterStoryID)}),
                             let next = firstSpeechableNovelStory(realm: realm, novelArray: filterdNovelArray) {
                            speechNextNovelWith(realm: realm, title: next.novel.title, story: next.story)
                            return
                        }else if repeatSpeechType == .GoToNextSameWebsiteNovel, let currentNovel = RealmNovel.SearchNovelWith(realm: realm, novelID: novelID), let currentWebSite = currentNovel.type == .UserCreated ? "" : URL(string: novelID)?.host,
                                 let filterdNovelArray = RealmNovel.GetAllObjectsWith(realm: realm)?.sorted(by: { $0.title < $1.title })
                                    .filter({
                                        guard let webSite = $0.type == .UserCreated ? "" : URL(string: $0.novelID)?.host else { return false }
                                        return $0.novelID != novelID &&
                                        webSite == currentWebSite &&
                                        ((($0.m_readingChapterReadingPoint + 5) < $0.m_readingChapterContentCount) || $0.m_readingChapterStoryID != $0.m_lastChapterStoryID)
                                    }),
                             let next = firstSpeechableNovelStory(realm: realm, novelArray: filterdNovelArray) {
                            speechNextNovelWith(realm: realm, title: next.novel.title, story: next.story)
                            return
                        }
                    }
                    
                    self.StopSpeech(realm: realm, stopAudioSession: false)
                    self.AnnounceSpeech(text: NSLocalizedString("SpeechViewController_SpeechStopedByEnd", comment: "読み上げが最後に達しました。")) {
                        self.StopAudioSession()
                    }
                }
            }
        }
    }
    
    var isPlayng : Bool {
        get {
            return speaker.isSpeaking || speaker.isWaitingToStart
        }
    }
    
    var readLocation : Int {
        get {
            return speaker.currentLocation
        }
    }
    func setReadLocationWith(realm:Realm, location:Int) {
        if let story = RealmStoryBulk.SearchStoryWith(realm: realm, storyID: self.storyID), story.content.unicodeScalars.count >= location && location >= 0 {
            self.speaker.SetSpeechLocation(location: location)
            // Realm に本物の栞を書くので、控えは要らなくなる。
            // 残すと、この後で別の経路(他端末からの同期や手動シーク)で動いた位置を
            // 古い控えで巻き戻しかねない。
            ReadingPositionBreadcrumbStore.clear()
            lastBreadcrumbBlockIndex = -1
            if story.readLocation(realm: realm) != location {
                NiftyUtility.DispatchSyncMainQueue {
                    RealmUtil.Write(withoutNotifying: [self.bookmarkObserverToken]) { (realm) in
                        story.SetCurrentReadLocationWith(realm: realm, location: location)
                    }
                }
            }
        }
    }
    
    var speechBlockArray : [CombinedSpeechBlock] {
        get {
            return speaker.speechBlockArray
        }
    }
    
    var currentBlock:CombinedSpeechBlock? {
        get { return speaker.currentBlock }
    }
    
    var currentBlockIndex:Int {
        get { return speaker.currentBlockIndex }
    }
    
    func isDummySpeechAlive() -> Bool {
        return speaker.isDummySpeechAlive()
    }
    
    @objc static func becomeActiveHandle() {
        /* // becomeActive のタイミングでこの判定をすべきかどうかがいまいちよくわからないので一旦ここでは判定しないことにします。
        let speaker = StorySpeaker.shared
        // 自分は発話しているつもりだけれど、
        // AVSpeechSynthesizer 的には発話が中断(Pause)しているということは、
        // 恐らく別アプリによって再生が停止するなどしていると判断する
        if speaker.isPlayng == true && speaker.speaker.isPausedBySynthesizerState == true {
            RealmUtil.RealmDispatchQueueAsyncBlock { (realm) in
                StorySpeaker.shared.StopSpeech(realm: realm)
            }
        }
         */
    }
    
    func GenerateWholeDisplayText() -> String {
        return speaker.speechBlockArray.reduce("") { $0 + $1.displayText }
    }
    
    #if false // AVSpeechSynthesizer を開放するとメモリ解放できそうなので必要なくなりました
    func ChangeSpeakerWillSpeakRangeType() {
        RealmUtil.RealmBlock { realm in
            guard let story = RealmStoryBulk.SearchStoryWith(realm: realm, storyID: self.storyID) else { return }
            self.speaker.ChangeSpeakerWillSpeakRangeType()
            self.SetStory(story: story, withUpdateReadDate: false)
        }
    }
    #endif
}

// Speaker(発話の最下層)に、上位の具象クラス名を出さずにオーディオセッション準備を委譲させるための実装。
// 「deactivate された状態/それをまたいだ synth への speak」による固着(synth wedge)を予防する。
extension StorySpeaker: SpeakerAudioSessionCoordinator {
    func prepareAudioSessionForSpeechSynchronously() {
        StorySpeaker.ensureAudioSessionActiveForSpeechSynchronously()
    }
    var audioSessionGeneration: Int {
        return StorySpeaker.audioSessionDeactivateGeneration
    }
}
