//
//  DownloadQueueHolder.swift
//  NovelSpeaker
//
//  Created by 飯村卓司 on 2019/05/22.
//  Copyright © 2019 IIMURA Takuji. All rights reserved.
//

import UIKit
import RealmSwift
import UserNotifications
#if !os(watchOS)
import FTLinearActivityIndicator
import BackgroundTasks
#endif

fileprivate class QueueItem {
    let novelID:String
    let updateFrequency:Double
    init(novelID:String, updateFrequency:Double) {
        self.novelID = novelID
        self.updateFrequency = updateFrequency
    }
    
    var hostName:String {
        get {
            if let url = URL(string: novelID), let host = url.host {
                return host
            }
            return ""
        }
    }
}

// novelID(String、内部的には URL文字列) を Queue として保持します。getNextQueue() で取り出して使いますが、
// 使い終わったら downloadDone() で使い終わった事を報告する義務があります。
// downloadDone() が行われないと、同一hostのQueueは取り出されません。
// 逆に言うと、この queue を使う事で、同一hostへの並列(同時)アクセスを防ぐことができます。
class DownloadQueueHolder: NSObject {
    let lock = NSLock()
    fileprivate var queue:[String:[QueueItem]] = [String:[QueueItem]]()
    var nowDownloading = [String:String]()
    // Routing state is cleared by Stop, but dispatched callbacks may still be alive.
    // Keep independent leases until each real operation has ended.
    private var workLeases = Set<UUID>()

    func beginWork() -> UUID {
        lock.lock(); defer { lock.unlock() }
        let token = UUID()
        workLeases.insert(token)
        return token
    }

    func endWork(_ token: UUID) {
        lock.lock(); defer { lock.unlock() }
        workLeases.remove(token)
    }

    var hasDownloadWork: Bool {
        lock.lock(); defer { lock.unlock() }
        return !workLeases.isEmpty || !nowDownloading.isEmpty || queue.values.contains { !$0.isEmpty }
    }

    
    func addQueue(novelArray:ThreadSafeReference<Results<RealmNovel>>) {
        RealmUtil.RealmBlock { (realm) -> Void in
            guard let novelArray = realm.resolve(novelArray) else { return }
            let novelLikeOrder = RealmGlobalState.GetInstanceWith(realm: realm)?.novelLikeOrder ?? List<String>()
            let downloadingNovelIDArray = GetCurrentDownloadingNovelIDArray()
            
            self.lock.lock()
            defer { self.lock.unlock() }
            for novel in novelArray {
                if novel.isNotNeedUpdateCheck { continue }
                if novel.type == .UserCreated {
#if !os(watchOS)
                    if NovelSpeakerUtility.IsRegisteredOuterNovel(novelID: novel.novelID) {
                        NovelSpeakerUtility.CheckAndUpdateRgisterdOuterNovel(novelID: novel.novelID)
                    }
#endif
                    continue
                }
                if novel.type != .URL { continue }
                if downloadingNovelIDArray.contains(novel.novelID) { continue }
                let updateFrequency = novel.updateFrequency(novelLikeOrder: novelLikeOrder)
                let item = QueueItem(novelID: novel.novelID, updateFrequency: updateFrequency)
                let hostName = item.hostName
                if var queueList = queue[hostName] {
                    if queueList.filter({$0.novelID == item.novelID}).first != nil {
                        continue
                    }
                    queueList.append(item)
                    queue[hostName] = queueList
                }else{
                    queue[hostName] = [item]
                }
            }
            for hostName in queue.keys {
                if let queueList = queue[hostName] {
                    queue[hostName] = queueList.sorted(by: { (a, b) -> Bool in
                        a.updateFrequency > b.updateFrequency
                    })
                }
            }
        }
    }
    
    func addQueue(novelID:String) {
        var updateFrequencyTmp:Double? = nil
        guard novelID.count > 0 else { return }
        RealmUtil.RealmBlock { (realm) -> Void in
            let novelLikeOrder = RealmGlobalState.GetInstanceWith(realm: realm)?.novelLikeOrder ?? List<String>()
            if let updateFrequency = RealmNovel.SearchNovelWith(realm: realm, novelID: novelID)?.updateFrequency(novelLikeOrder: novelLikeOrder) {
                updateFrequencyTmp = updateFrequency
            }
        }
        guard let updateFrequency = updateFrequencyTmp else { return }
        self.lock.lock()
        defer { self.lock.unlock() }
        let item = QueueItem(novelID: novelID, updateFrequency: updateFrequency)
        let hostName = item.hostName
        if var queueList = queue[hostName] {
            for queue in queueList {
                if queue.novelID == item.novelID {
                    return
                }
            }
            queueList.append(item)
            queue[hostName] = queueList.sorted(by: { (a, b) -> Bool in
                a.updateFrequency > b.updateFrequency
            })
        }else{
            queue[hostName] = [item]
        }
    }
    func downloadDone(novelID:String) {
        self.lock.lock()
        defer { self.lock.unlock() }
        let item = QueueItem(novelID: novelID, updateFrequency: 0.0)
        let hostName = item.hostName
        nowDownloading.removeValue(forKey: hostName)
    }
    func getNextQueue() -> String? {
        var item:QueueItem = QueueItem(novelID: "", updateFrequency: -1.0)
        self.lock.lock()
        defer { self.lock.unlock() }
        for hostName in queue.keys {
            if nowDownloading.keys.contains(hostName) {
                continue
            }
            guard let itemList = queue[hostName], let targetItem = itemList.first else { continue }
            if item.updateFrequency < targetItem.updateFrequency {
                item = targetItem
            }
        }
        if item.novelID == "" {
            // 一通りダウンロードが終わったようなのでその時点でのcookieを保存します
            HTTPCookieSyncTool.shared.Save()
            return nil
        }
        if var itemList = queue[item.hostName] {
            itemList.removeFirst()
            queue[item.hostName] = itemList
        }
        nowDownloading[item.hostName] = item.novelID
        
        return item.novelID
    }
    
    func GetCurrentDownloadingNovelIDArray() -> [String] {
        self.lock.lock()
        defer { self.lock.unlock() }
        return Array(nowDownloading.values)
    }
    func GetCurrentQueuedNovelIDArray() -> [String] {
        var result:[String] = []
        self.lock.lock()
        defer { self.lock.unlock() }
        for items in queue.values {
            result.append(contentsOf: items.map({ (item) -> String in
                return item.novelID
            }))
        }
        return result
    }
    func GetCurrentDownloadStatusSummary() -> String {
        self.lock.lock()
        defer { self.lock.unlock() }
        var resultMap:[String:Int] = [:]
        for (key, item) in queue {
            resultMap[key] = item.count
        }
        for host in nowDownloading.keys {
            if var v = resultMap[host] {
                v += 1
            }else{
                resultMap[host] = 1
            }
        }
        return resultMap.map({"\($0.key): \($0.value)"}).joined(separator: "\n")
    }
    func ClearAllQueue() {
        self.lock.lock()
        defer { self.lock.unlock() }
        self.nowDownloading.removeAll()
        self.queue.removeAll()
    }
}

// 一定時間に一回しか動かさないようにする。
fileprivate func delayQueue(queuedDate: Date, delayTime: TimeInterval, block:@escaping ()->Void) {
    let now = Date()
    let diffTime = queuedDate.timeIntervalSince1970 - now.timeIntervalSince1970 + delayTime
    if diffTime < 0 {
        DispatchQueue.global(qos: .utility).async {
            block()
        }
    }else{
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + diffTime) {
            block()
        }
    }
}

struct NovelDownloadThrottleParameters: Equatable {
    let maxSimultaneousDownloadCount:Int
    let queueDelayTime:TimeInterval
}

struct NovelDownloadThrottleStatus: Equatable {
    let thermalStateRawValue:Int
    let isLowPowerModeEnabled:Bool
    let parameters:NovelDownloadThrottleParameters
    let isOverrideActive:Bool
}

struct NovelDownloadThrottleSettings {
    var isDynamicThrottleEnabled = true
    var baseMaxSimultaneousDownloadCount = 5
    let minimumThrottledSimultaneousDownloadCount = 1
    var minimumQueueDelayTime:TimeInterval = 1.05
    let seriousQueueDelayTime:TimeInterval = 2.10
    let criticalQueueDelayTime:TimeInterval = 4.20
}

enum NovelDownloadThrottlePolicy {
    static func parameters(thermalState: ProcessInfo.ThermalState, isLowPowerModeEnabled: Bool, settings: NovelDownloadThrottleSettings) -> NovelDownloadThrottleParameters {
        let baseParallelCount = max(1, settings.baseMaxSimultaneousDownloadCount)
        let minimumParallelCount = min(baseParallelCount, max(1, settings.minimumThrottledSimultaneousDownloadCount))
        guard settings.isDynamicThrottleEnabled else {
            return NovelDownloadThrottleParameters(maxSimultaneousDownloadCount: baseParallelCount, queueDelayTime: settings.minimumQueueDelayTime)
        }
        
        var parallelCount = baseParallelCount
        var delayTime = settings.minimumQueueDelayTime
        switch thermalState {
        case .nominal:
            break
        case .fair:
            parallelCount = max(minimumParallelCount, min(baseParallelCount, max(3, baseParallelCount - 1)))
            delayTime = max(delayTime, 1.20)
        case .serious:
            parallelCount = max(1, min(minimumParallelCount, 2))
            delayTime = max(delayTime, settings.seriousQueueDelayTime)
        case .critical:
            parallelCount = 1
            delayTime = max(delayTime, settings.criticalQueueDelayTime)
        @unknown default:
            parallelCount = max(1, min(minimumParallelCount, 2))
            delayTime = max(delayTime, settings.seriousQueueDelayTime)
        }
        if isLowPowerModeEnabled {
            parallelCount = max(1, parallelCount - 1)
            delayTime = max(delayTime, settings.minimumQueueDelayTime + 0.35)
        }
        return NovelDownloadThrottleParameters(maxSimultaneousDownloadCount: parallelCount, queueDelayTime: delayTime)
    }
}

// RealmStoryBulk を使う時に、Bulk で分割される分のStoryを「ちょうどよく」Writeするために write を保留するclass
class StoryBulkWritePool {
    let lock = NSLock()
    let novelID:String
    var storyArray:[Story] = []
    
    public init(novelID:String) {
        self.novelID = novelID
    }
    
    public func Flush() {
        lock.lock()
        defer { lock.unlock() }
        RealmUtil.Write { (realm) in
            if let novel = RealmNovel.SearchNovelWith(realm: realm, novelID: novelID) {
                let lastStory = RealmStoryBulk.SetStoryArrayWith_new2(realm: realm, novelID: novelID, storyArray: storyArray)
                if let lastStory = lastStory {
                    novel.m_lastChapterStoryID = lastStory.storyID
                    novel.lastDownloadDate = lastStory.downloadDate
                }
                /*
                if let firstStory = storyArray.first, firstStory.chapterNumber == 1 {
                    novel.m_readingChapterStoryID = firstStory.storyID
                }
                */
                novel.AppendDownloadDate(realm: realm, dateArray: storyArray.map({$0.downloadDate}))
                realm.add(novel, update: .modified)
            }
        }
        storyArray.removeAll()
    }
    
    public func AddStory(story:Story) {
        /* // 同じStoryが登録されていても無視して古いのを優先して保存するようにしたのでチェックは外します
        // TODO: 同じStoryが登録されている場合があるのでチェックしています。
        // 本来ならこの操作は必要無いはずです。
        if storyArray.count <= 0 {
            if RealmUtil.RealmBlock(block: { (realm) -> Bool in
                let (_, lastChapterNumber, _) = RealmStoryBulk.CountStoryFor(realm: realm, novelID: story.novelID)
                print("novel.lastChapterNumber: \(lastChapterNumber), story.chapterNumber: \(story.chapterNumber)")
                if story.chapterNumber != (lastChapterNumber + 1) {
                    AppInformationLogger.AddLog(message: "StoryBulkWritePool.AddStory() で不正なchapterNumberのStoryが登録されようとしている", appendix: [
                        "StoryID": story.storyID,
                        "novel.lastChapterNumber +1 != story.chapterNumber": "\(lastChapterNumber) +1 != \(story.chapterNumber)",
                        "既に writePool に保存されている Story の数": "なし",
                        "stackTrace": NiftyUtility.GetStackTrace(),
                    ], isForDebug: true)
                    if story.chapterNumber == lastChapterNumber {
                        return true
                    }
                }
                return false
            }) {
                AppInformationLogger.AddLog(message: "リカバリできそうなのでこの Story は無視します。", appendix: ["StoryID": story.storyID], isForDebug: true)
                return
            }
        }else if let lastChapterNumber = storyArray.last?.chapterNumber, story.chapterNumber != (lastChapterNumber + 1) {
            AppInformationLogger.AddLog(message: "StoryBulkWritePool.AddStory() で不正なchapterNumberのStoryが登録されようとしている", appendix: [
                "StoryID": story.storyID,
                "novel.lastChapterNumber": "\(lastChapterNumber)",
                "既に writePool に保存されている Story の数": "\(storyArray.count)",
                "stackTrace": NiftyUtility.GetStackTrace(),
            ], isForDebug: true)
            if story.chapterNumber == lastChapterNumber {
                AppInformationLogger.AddLog(message: "リカバリできそうなのでこの Story は無視します。", appendix: ["StoryID": story.storyID], isForDebug: true)
                return
            }
        }
         */
        lock.lock()
        storyArray.append(story)
        let storyArrayCount:Int = storyArray.count
        lock.unlock()
        let chapterNumber = story.chapterNumber
        let maxLength = RealmStoryBulk.bulkCount - ((chapterNumber - 1) % RealmStoryBulk.bulkCount)
        if NovelDownloadQueue.shared.currentDownloadingNovelCount <= 1 || storyArrayCount >= maxLength || RealmStoryBulk.StoryIDToNovelID(storyID: StorySpeaker.shared.storyID) == novelID {
            Flush()
        }
    }
}

// 一つの小説をダウンロードしようとします。
// startDownload() を呼び出す事でダウンロードを開始します。
// ダウンロードが正常に終了したら successAction を、何らかの問題で失敗終了したら failedAction が呼び出されます。
// 注意：小説と最初の章が登録されている必要があります。つまり、続きの章のダウンロード用の物になります。
class NovelDownloader : NSObject {
    // 一度にダウンロードされる章の最大数
    static var maxCount = 50000
    static var isBulkBasedStoredChapterSkipEnabled = true
    // ダウンロードを止めたい時に true を入れます。
    static var isDownloadStop : Bool {
        get {
            return NovelDownloadQueue.shared.isDownloadStop
        }
    }
    static var writePool:[String:StoryBulkWritePool] = [:]
    static func FlushAllWritePool() {
        writePoolLock.lock()
        for (_, pool) in writePool {
            pool.Flush()
        }
        writePool.removeAll()
        writePoolLock.unlock()
    }
    static let writePoolLock = NSLock()
    static func addWritePool(novelID:String, story:Story) {
        writePoolLock.lock()
        defer { writePoolLock.unlock() }
        if let pool = writePool[novelID] {
            pool.AddStory(story: story)
        }else{
            let pool = StoryBulkWritePool(novelID: novelID)
            pool.AddStory(story: story)
            writePool[novelID] = pool
        }
    }
    @discardableResult
    static func flushWritePool(novelID:String) -> Bool {
        writePoolLock.lock()
        defer { writePoolLock.unlock() }
        if let pool = writePool.removeValue(forKey: novelID) {
            pool.Flush()
            return true
        }
        return false
    }
    
    static func startDownload(novelID:String, fetcher:StoryFetcher, currentState:StoryState? = nil, chapterNumber:Int = 0, downloadCount:Int = 0, successAction:@escaping ((_ novelID:String, _ downloadCount:Int)->Void), failedAction:@escaping ((_ novelID: String, _ downloadCount:Int, _ errorDescription:String)->Void)) {
        BehaviorLogger.AddLogSimple(description: "startDownload: \(novelID), chapter: \(chapterNumber)")
        if isDownloadStop {
            flushWritePool(novelID: novelID)
            BehaviorLogger.AddLogSimple(description: "NovelDownloader.downloadOnce(): isDownloadStop が true であったのでダウンロードを終了します。novelID: \(novelID)")
            successAction(novelID, 0)
            return
        }
        if downloadCount > NovelDownloader.maxCount {
            flushWritePool(novelID: novelID)
            BehaviorLogger.AddLogSimple(description: "NovelDownloader.downloadOnce(): ダウンロード回数が規定値(\(NovelDownloader.maxCount))を超えたのでダウンロードを終了します。novelID: \(novelID)")
            successAction(novelID, downloadCount)
            return
        }
        func failedSearchNovel(hint:String) {
            flushWritePool(novelID: novelID)
            let msg = NSLocalizedString("NovelDownloader_InvalidNovelID", comment: "小説のダウンロードに失敗しました。ダウンロードするためのデータ(URL等)を取得できずにダウンロードを開始できませんでした。小説データが保存されていないか削除された等の問題がありそうです。") + "\n(novelID: \"\(novelID)\", hint: \(hint))"
            BehaviorLogger.AddLogSimple(description: msg)
            failedAction(novelID, 0, msg)
        }
        var isNovelAlive:Bool = true
        var lastChapter:Story? = nil
        RealmUtil.RealmBlock { (realm) -> Void in
            if let novel = RealmNovel.SearchNovelWith(realm: realm, novelID: novelID) {
                // novel.m_lastChapterStoryID は無視して StoryBulk 側のデータを使う事にします
                let storySequenceStatus = RealmStoryBulk.AnalyzeStorySequenceFor(realm: realm, novelID: novel.novelID)
                let lastChapterNumber = storySequenceStatus.lastChapterNumber
                let overallLastStory = storySequenceStatus.overallLastStory
                // 途中で chapterNumber が歯抜けになっている場合には、その一つ前の chapter から読み込みを再開できるようにします。
                // chapterNumber == 0 の場合のみ(初回キック時のみ)ギャップ検出による再開位置の変更を行います。
                if chapterNumber == 0,
                   let continuousLastStory = storySequenceStatus.continuousLastStory,
                   let overallLastStory = overallLastStory,
                   continuousLastStory.chapterNumber < lastChapterNumber {
                    // continuousLastStory.chapterNumber + 1 以降のどこかで欠番が発生していると判断できるので、
                    // その一つ前の章 (continuousLastStory) から再読み込みを開始します。
                    lastChapter = continuousLastStory
                    BehaviorLogger.AddLogSimple(description: "startDownload: detected missing chapter. novelID: \(novelID), restartFromChapter: \(continuousLastStory.chapterNumber), lastChapterNumber: \(lastChapterNumber)")
                }else{
                    lastChapter = overallLastStory
                }
                // 一応 m_lastChapterStoryID が違うようであれば書き換えておきます。
                if let lastStory = overallLastStory {
                    if novel.m_lastChapterStoryID != RealmStoryBulk.CreateUniqueID(novelID: novelID, chapterNumber: lastStory.chapterNumber) {
                        RealmUtil.WriteWith(realm: realm) { realm in
                            novel.m_lastChapterStoryID = RealmStoryBulk.CreateUniqueID(novelID: novelID, chapterNumber: lastStory.chapterNumber)
                            realm.add(novel, update: .modified)
                        }
                    }
                }
            }else{
                isNovelAlive = false
            }
        }
        if isNovelAlive == false {
            failedSearchNovel(hint: "SearchNovelWith() failed.")
            return
        }
        var chapterNumber = chapterNumber
        var lastDownloadURLTmp:URL? = nil
        if chapterNumber == 0 { // 初期状態なら
            // 読み込まれている分は飛ばして最後のURLから再開
            if let lastChapter = lastChapter, let targetURL = URL(string: lastChapter.url) {
                chapterNumber = lastChapter.chapterNumber
                lastDownloadURLTmp = targetURL
                // 章が読み込まれていないのなら最初の章を読み込む
            }else if let targetURL = URL(string: novelID) {
                chapterNumber = 1
                lastDownloadURLTmp = targetURL
            }else{
                // 章もなければ novelID もURLではない。エラーだ。(´・ω・`)
                failedSearchNovel(hint: "invalid novelID or no story")
                return
            }
        }
        let queuedDate = Date()
        var state:StoryState
        if let currentState = currentState {
            state = currentState
        }else if let lastDownloadURL = lastDownloadURLTmp {
            print("lastDownloadURL:", lastDownloadURL.absoluteString)
            state = StoryFetcher.CreateFirstStoryStateWithoutCheckLoadSiteInfo(url: lastDownloadURL, cookieString: "", previousContent: nil)
        }else{
            failedSearchNovel(hint: "currentState and lastDownloadURL is nil.")
            return
        }
        // Skip already-downloaded continuous ranges (when the next chapter also exists).
        // This reduces unnecessary access while still allowing next-link discovery.
        RealmUtil.RealmBlock { realm in
            var nextChapter = chapterNumber
            var updatedState = state
            if isBulkBasedStoredChapterSkipEnabled {
                if let skipResult = RealmStoryBulk.FindLastCachedStoryChapterWith(realm: realm, novelID: novelID, chapterNumber: nextChapter),
                   skipResult.chapterNumber > nextChapter,
                   let nextUrl = skipResult.storyURL {
                    nextChapter = skipResult.chapterNumber
                    updatedState = StoryFetcher.CreateFirstStoryStateWithoutCheckLoadSiteInfoWith(siteInfoArray: updatedState.siteInfoArray, url: nextUrl, cookieString: updatedState.cookieString, previousContent: nil)
                }
            }else{
                while RealmStoryBulk.SearchStoryWith(realm: realm, novelID: novelID, chapterNumber: nextChapter) != nil,
                      let nextStory = RealmStoryBulk.SearchStoryWith(realm: realm, novelID: novelID, chapterNumber: nextChapter + 1),
                      let nextUrl = URL(string: nextStory.url) {
                    nextChapter += 1
                    updatedState = StoryFetcher.CreateFirstStoryStateWithoutCheckLoadSiteInfoWith(siteInfoArray: updatedState.siteInfoArray, url: nextUrl, cookieString: updatedState.cookieString, previousContent: nil)
                }
            }
            chapterNumber = nextChapter
            state = updatedState
        }
        fetcher.novelIDForImportSetting = novelID
        fetcher.FetchNext(currentState: state, successAction: { (state) in
            if isDownloadStop {
                flushWritePool(novelID: novelID)
                BehaviorLogger.AddLogSimple(description: "NovelDownloader.downloadOnce(): isDownloadStop が true であったのでダウンロードを終了します(FetchNext完了時)。novelID: \(novelID)")
                successAction(novelID, 0)
                return
            }
            RealmUtil.RealmBlock { (realm) -> Void in
                guard let novel = RealmNovel.SearchNovelWith(realm: realm, novelID: novelID) else {
                    failedSearchNovel(hint: "SearchNovel failed in FetchNext success handler")
                    return
                }
                let lastChapter = novel.lastChapterWith(realm: realm)
                if chapterNumber == 1 && lastChapter == nil {
                    // 章が一つもダウンロードされていないようなので、
                    // 恐らくは小説名なども登録されていないと思われるため、
                    // このタイミングで小説名等をNovelに書き込む。
                    RealmUtil.WriteWith(realm: realm) { (realm) in
                        if let title = state.title, novel.title.count <= 0 {
                            novel.title = title
                        }
                        if let author = state.author, novel.writer.count <= 0 {
                            novel.writer = author
                        }
                        realm.add(novel, update: .modified)
                        for keyword in state.tagArray {
                            RealmNovelTag.AddTag(realm: realm, name: keyword, novelID: novelID, type: RealmNovelTag.TagType.Keyword)
                        }
                    }
                }
                var nextChapterNumber = chapterNumber
                // まだ保存されていない章であれば追加するために writePool に入れておきます。
                // 既に同じ chapterNumber の Story が存在する場合は追加せず読み飛ばします。
                if let content = state.content {
                    //print("NDMCT: FetchNext chapter=\(chapterNumber) hasContent=\(content.count) exists=\(RealmStoryBulk.SearchStoryWith(realm: realm, novelID: novelID, chapterNumber: chapterNumber) != nil)")
                    if content.count <= 0 {
                        // 登録できそうな章ではあったけれど内容が無い場合は登録しません。
                        // その場合は nextChapterNumber が増えることもありません。
                    } else if RealmStoryBulk.SearchStoryWith(realm: realm, novelID: novelID, chapterNumber: chapterNumber) != nil {
                        // 既に存在する章だったようなので読み飛ばします
                        print("story \(chapterNumber) not add queue (already exists story)")
                        nextChapterNumber += 1
                    } else {
                        var story = Story()
                        story.novelID = novelID
                        story.chapterNumber = chapterNumber
                        story.content = content.replacingOccurrences(of: "\u{00}", with: "")
                        if let subtitle = state.subtitle {
                            story.subtitle = subtitle
                        }
                        story.url = state.url.absoluteString
                        story.downloadDate = queuedDate
                        // storyの書き込み自体は writePool に突っ込んで後でやってもらうことにします。
                        addWritePool(novelID: novelID, story: story)
                        nextChapterNumber += 1
                    }
                } else {
                    // content が無い(何も取り込めなかった)場合は読み飛ばします
                    print("story \(chapterNumber) not add queue (no content)")
                    nextChapterNumber += 1
                }
                if !state.IsNextAlive {
                    //print("NovelDownloader.startDownload() IsNextAlive is false quit. \(state.url.absoluteString)")
                    successAction(novelID, downloadCount)
                    return
                }
                if let nextUrl = state.nextUrl, nextUrl == state.url {
                    //print("NovelDownloader.startDownload() IsNextAlive is true, but nextUrl is same current URL. then quit: \(state.url.absoluteString)")
                    successAction(novelID, downloadCount)
                    return
                }
                if let firstPageLink = state.firstPageLink, firstPageLink == state.url {
                    //print("NovelDownloader.startDownload() IsNextAlive is true, but firstPageLink is same current URL. then quit: \(state.url.absoluteString)")
                    successAction(novelID, downloadCount)
                    return
                }
                let dummyDate:Date
                if state.isCanFetchNextImmediately {
                    dummyDate = Date(timeIntervalSince1970: 0)
                }else{
                    dummyDate = queuedDate
                }
                let queueDelayTime = NovelDownloadQueue.shared.currentQueueDelayTime
                delayQueue(queuedDate: dummyDate, delayTime: queueDelayTime, block: {
                    startDownload(novelID: novelID, fetcher: fetcher, currentState: state.CreateNextState(), chapterNumber: nextChapterNumber, downloadCount: downloadCount + 1, successAction: successAction, failedAction: failedAction)
                })
            }
        }) { (url, errorString) in
            flushWritePool(novelID: novelID)
            let msg = NSLocalizedString("NovelDownloader_htmlStoryIsNil", comment: "小説のダウンロードに失敗しました。") + "(novelID: \"\(novelID)\", url: \(url.absoluteString), errString: \(errorString))"
            BehaviorLogger.AddLogSimple(description: msg)
            failedAction(novelID, 0, msg)
        }
    }
}

class NovelDownloadQueue : NSObject {
    @objc static let shared = NovelDownloadQueue()
    private let queueHolder = DownloadQueueHolder()
    /// Actual queued, preparing, or dispatched work; independent of the icon badge.
    var hasDownloadWork: Bool { queueHolder.hasDownloadWork }
    var throttleSettings = NovelDownloadThrottleSettings()
    private(set) var currentThrottleParameters = NovelDownloadThrottleParameters(maxSimultaneousDownloadCount: 5, queueDelayTime: 1.05)
    private var throttleOverride:NovelDownloadThrottleParameters? = nil
    private var lastLoggedThrottleStatus:NovelDownloadThrottleStatus? = nil
    let lock = NSLock()
    var downloadSuccessNovelIDSet = Set<String>()
    var downloadEndedNovelIDSet = Set<String>()
    public var isDownloadStop = true
    let semaphore = DispatchSemaphore(value: 0)
    
    let cacheFileExpireTimeinterval:Double = 60*60*6
    let DownloadCountKey = "NovelDownloadQueue_DownloadCount"
    let AlreadyBackgroundFetchedNovelIDListKey = "NovelDownloadQueue_AlreadyBackgroundFetchedNovelIDList"
    let backgroundFetchDeadlineTimeInSec:Double = 23.0

    private override init() {
        super.init()
        ReloadThrottleSettings()
        NovelSpeakerNotificationTool.addObserver(selfObject: ObjectIdentifier(self), name: Notification.Name.NovelSpeaker.GlobalStateChanged, queue: .main) { _ in
            self.ReloadThrottleSettings()
        }
        startQueueWatcher()
        #if !os(watchOS) && !targetEnvironment(macCatalyst)
        IrodoriAllocationTrace.observe(downloads: self)
        #endif
    }
    
    func ReloadThrottleSettings() {
        RealmUtil.RealmBlock { realm in
            guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm) else { return }
            self.throttleSettings.isDynamicThrottleEnabled = globalState.isDynamicNovelDownloadThrottleEnabled
            self.throttleSettings.baseMaxSimultaneousDownloadCount = min(10, max(1, globalState.baseMaxConcurrentNovelDownloadCount))
        }
        self.currentThrottleParameters = NovelDownloadThrottlePolicy.parameters(thermalState: ProcessInfo.processInfo.thermalState, isLowPowerModeEnabled: ProcessInfo.processInfo.isLowPowerModeEnabled, settings: throttleSettings)
    }
    
    func updateNetworkActivityIndicatorStatus(){
        #if !os(watchOS)
        let activityIndicatorID = "NovelDownloadQueue"
        DispatchQueue.main.async {
            if self.queueHolder.GetCurrentDownloadingNovelIDArray().count > 0 {
                ActivityIndicatorManager.enable(id: activityIndicatorID)
            }else{
                ActivityIndicatorManager.disable(id: activityIndicatorID)
            }
        }
        #endif
    }
    
    var currentDownloadingNovelCount:Int {
        get {
            return self.queueHolder.GetCurrentDownloadingNovelIDArray().count
        }
    }
    
    func recalculateThrottleParameters() {
        let thermalState = ProcessInfo.processInfo.thermalState
        let isLowPowerModeEnabled = ProcessInfo.processInfo.isLowPowerModeEnabled
        if let throttleOverride = throttleOverride {
            currentThrottleParameters = throttleOverride
            logThrottleStatusIfNeeded(thermalState: thermalState, isLowPowerModeEnabled: isLowPowerModeEnabled, parameters: throttleOverride, isOverrideActive: true)
            return
        }
        currentThrottleParameters = NovelDownloadThrottlePolicy.parameters(thermalState: thermalState, isLowPowerModeEnabled: isLowPowerModeEnabled, settings: throttleSettings)
        logThrottleStatusIfNeeded(thermalState: thermalState, isLowPowerModeEnabled: isLowPowerModeEnabled, parameters: currentThrottleParameters, isOverrideActive: false)
    }
    
    private func logThrottleStatusIfNeeded(thermalState: ProcessInfo.ThermalState, isLowPowerModeEnabled: Bool, parameters: NovelDownloadThrottleParameters, isOverrideActive: Bool) {
        let status = NovelDownloadThrottleStatus(thermalStateRawValue: thermalState.rawValue, isLowPowerModeEnabled: isLowPowerModeEnabled, parameters: parameters, isOverrideActive: isOverrideActive)
        guard lastLoggedThrottleStatus != status else { return }
        lastLoggedThrottleStatus = status
        AppInformationLogger.AddLog(message: "NovelDownloadQueue throttle changed", appendix: [
            "thermalState": thermalStateDescription(thermalState),
            "isLowPowerModeEnabled": isLowPowerModeEnabled ? "true" : "false",
            "parallelCount": "\(parameters.maxSimultaneousDownloadCount)",
            "queueDelayTime": String(format: "%.2f", parameters.queueDelayTime),
            "isOverrideActive": isOverrideActive ? "true" : "false",
        ], isForDebug: true)
    }
    
    private func thermalStateDescription(_ thermalState: ProcessInfo.ThermalState) -> String {
        switch thermalState {
        case .nominal:
            return "nominal"
        case .fair:
            return "fair"
        case .serious:
            return "serious"
        case .critical:
            return "critical"
        @unknown default:
            return "unknown(\(thermalState.rawValue))"
        }
    }
    
    var currentQueueDelayTime:TimeInterval {
        recalculateThrottleParameters()
        return currentThrottleParameters.queueDelayTime
    }
    
    var currentMaxSimultaneousDownloadCount:Int {
        recalculateThrottleParameters()
        return currentThrottleParameters.maxSimultaneousDownloadCount
    }
    
    func dispatch() {
        let maxSimultaneousDownloadCount = self.currentMaxSimultaneousDownloadCount
        while self.isDownloadStop == false && self.queueHolder.GetCurrentDownloadingNovelIDArray().count < maxSimultaneousDownloadCount {
            let workToken = self.queueHolder.beginWork()
            guard let nextTargetNovelID = self.queueHolder.getNextQueue() else {
                self.queueHolder.endWork(workToken)
                break
            }
            StoryHtmlDecoder.shared.WaitLoadSiteInfoReady { errorString in
                // TODO: SiteInfo の load に失敗した時用の処理が書かれていない
                if let errorString = errorString {
                    AppInformationLogger.AddLog(message: NSLocalizedString("NovelDownloadQueue_DownloadFailedByErrorSiteInfo", comment: "SiteInfo の読み込みが失敗しているようなのでダウンロードを諦めます"), appendix: ["novelID": nextTargetNovelID, "errorString": errorString], isForDebug: true)
                    self.downloadStop()
                    self.queueHolder.endWork(workToken)
                    self.updateNetworkActivityIndicatorStatus()
                    NovelSpeakerNotificationTool.AnnounceDownloadStatusChanged()
                    return
                }
                let queuedDate = Date()
                print("startDownload: \(nextTargetNovelID)")
                NovelSpeakerNotificationTool.AnnounceDownloadStatusChanged()
                let fetcher = StoryFetcher()
                NovelDownloader.startDownload(novelID: nextTargetNovelID, fetcher: fetcher, successAction: { (novelID, downloadCount) in
                    self.queueHolder.downloadDone(novelID: nextTargetNovelID)
                    self.queueHolder.endWork(workToken)
                    self.lock.lock()
                    defer { self.lock.unlock() }
                    if downloadCount > 0 {
                        self.downloadSuccessNovelIDSet.insert(nextTargetNovelID)
                    }
                    self.downloadEndedNovelIDSet.insert(nextTargetNovelID)
                    self.updateNetworkActivityIndicatorStatus()
                    NovelSpeakerNotificationTool.AnnounceDownloadStatusChanged()
                    let queueDelayTime = self.currentQueueDelayTime
                    delayQueue(queuedDate: queuedDate, delayTime: queueDelayTime, block: {
                        self.semaphore.signal()
                    })
                }, failedAction: { (novelID, downloadCount, errorMessage) in
                    self.queueHolder.downloadDone(novelID: nextTargetNovelID)
                    self.queueHolder.endWork(workToken)
                    self.lock.lock()
                    defer { self.lock.unlock() }
                    self.downloadEndedNovelIDSet.insert(nextTargetNovelID)
                    self.updateNetworkActivityIndicatorStatus()
                    NovelSpeakerNotificationTool.AnnounceDownloadStatusChanged()
                    let queueDelayTime = self.currentQueueDelayTime
                    delayQueue(queuedDate: queuedDate, delayTime: queueDelayTime, block: {
                        self.semaphore.signal()
                    })
                })
            }
        }
        self.updateNetworkActivityIndicatorStatus()
        NovelSpeakerNotificationTool.AnnounceDownloadStatusChanged()
    }
    
    func startQueueWatcher() {
        DispatchQueue.global(qos: .utility).async {
            while true {
                self.semaphore.wait()
                self.dispatch()
            }
        }
    }
    
    func addQueue(novelID:String) {
        let workToken = queueHolder.beginWork()
        defer { queueHolder.endWork(workToken) }
        NovelSpeakerUtility.CheckAndRecoverStoryCount(novelID: novelID)
        #if !os(watchOS)
        if NovelSpeakerUtility.IsRegisteredOuterNovel(novelID: novelID) {
            NovelSpeakerUtility.CheckAndUpdateRgisterdOuterNovel(novelID: novelID)
            return
        }
        #endif
        self.queueHolder.addQueue(novelID: novelID)
        self.downloadStart()
    }

    var AddQueueIsActive = false
    func addQueueArray(novelArray:ThreadSafeReference<Results<RealmNovel>>) {
        let workToken = queueHolder.beginWork()
        defer { queueHolder.endWork(workToken) }
        if AddQueueIsActive { return }
        AddQueueIsActive = true
        defer { AddQueueIsActive = false }
        self.downloadStop()
        self.queueHolder.addQueue(novelArray: novelArray)
        NovelSpeakerNotificationTool.AnnounceDownloadStatusChanged()
        self.downloadStart()
    }
    
    func addQueueArray(novelIDArray:[String]) {
        let workToken = queueHolder.beginWork()
        defer { queueHolder.endWork(workToken) }
        RealmUtil.RealmBlock { realm in
            guard let novelArray = RealmNovel.SearchNovelWith(realm: realm, novelIDArray: novelIDArray) else { return }
            self.addQueueArray(novelArray: ThreadSafeReference(to: novelArray))
        }
    }
    
    func ClearAllDownloadQueue() {
        downloadStop()
        self.queueHolder.ClearAllQueue()
    }

    // ダウンロードを再開します。(semaphore.signal() を呼ぶ事で強制的に一回 queue の確認を走らせます)
    func downloadStart() {
        self.isDownloadStop = false
        semaphore.signal()
        #if !os(watchOS) && !targetEnvironment(macCatalyst)
        IrodoriAllocationTrace.downloadCommand("start_requested")
        #endif
    }
    
    func downloadStop() {
        self.isDownloadStop = true
        self.queueHolder.ClearAllQueue()
        #if !os(watchOS) && !targetEnvironment(macCatalyst)
        IrodoriAllocationTrace.downloadCommand("stop_requested")
        #endif
    }
    
    @objc static func DownloadFlush() -> Int {
        let currentQueuedCount = NovelDownloadQueue.shared.GetCurrentQueuedNovelIDArray().count
        NovelDownloadQueue.shared.downloadStop()
        NovelDownloader.FlushAllWritePool()
        HTTPCookieSyncTool.shared.SaveSync()
        return currentQueuedCount
    }
    
    func GetCurrentDownloadingNovelIDArray() -> [String] {
        return self.queueHolder.GetCurrentDownloadingNovelIDArray()
    }
    func GetCurrentQueuedNovelIDArray() -> [String] {
        return self.queueHolder.GetCurrentQueuedNovelIDArray()
    }
    func GetCurrentDownloadStatusSummary() -> String {
        return self.queueHolder.GetCurrentDownloadStatusSummary()
    }

    #if !os(watchOS)
    // Background Process で 30秒の壁を破るの話
    // https://grandbig.github.io/blog/2019/09/22/backgroundtasks/
    let BackgroundProcessIdentifier = "com.limuraproducts.novelspeaker.backgroundprocessingtask"
    @objc func RegisterBackgroundProcess() {
        if #available(iOS 13.0, macOS 11.0, *) {
            BGTaskScheduler.shared.register(forTaskWithIdentifier: self.BackgroundProcessIdentifier, using: nil) { (task) in
                // Operation class を使ってゴニョゴニョやるのが普通っぽいけど
                // どうせ一つしかタスク走らないしコレでいいのではないかしらん……？
                guard let task = task as? BGProcessingTask else { return }
                self.scheduleBackgroundProcess()
                task.expirationHandler = {
                    NovelDownloadQueue.shared.downloadStop()
                    task.setTaskCompleted(success: false)
                }
                // ここで main thread にして DoBackgroundFetch() を呼び出さないと Timer が発火しないのでダウンロードがいつまでも回り続けてしまう
                DispatchQueue.main.async {
                    NovelDownloadQueue.shared.DoBackgroundFetch(timeoutTimeInterval: 60*5) { (successCount) in
                        task.setTaskCompleted(success: true)
                    }
                }
            }
        }
    }
    
    @objc func scheduleBackgroundProcess() {
        if #available(iOS 13.0, macOS 11.0, *) {
            if CoreDataToRealmTool.IsNeedMigration() {
                return
            }
            let isBackgroundNovelFetchEnabled = RealmUtil.RealmBlock { (realm) -> Bool in
                guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm) else { return false }
                return globalState.isBackgroundNovelFetchEnabled
            }
            if isBackgroundNovelFetchEnabled == false { return }
            let request = BGProcessingTaskRequest(identifier: self.BackgroundProcessIdentifier)
            request.requiresNetworkConnectivity = true
            request.requiresExternalPower = false
            request.earliestBeginDate = Date(timeIntervalSinceNow: 60*60)
            do {
                try BGTaskScheduler.shared.submit(request)
            }catch{
                print("BGTask schedule failed. \(error)")
            }
        }
    }
    #endif

    @objc func StartBackgroundFetchIfNeeded() {
        #if !os(watchOS)
        if CoreDataToRealmTool.IsNeedMigration() {
            // 起動時に background fetch を叩くのだけれど、Realm への移行が行われる段階の時は Realm object を作ってしまうとファイルができてしまうので実行させません。
            // TODO: つまり、移行が終わったら StartBackgroundFetchIfNeeded() を呼び出す必要があるのだけれどそれをやっていないはず。
            return
        }
        RealmUtil.RealmBlock { (realm) -> Void in
            guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm) else { return }
            if !globalState.isBackgroundNovelFetchEnabled {
                DispatchQueue.main.async {
                    // TODO: setMinimumBackgroundFetchInterval は deprecated らしいので対応すべき(直上のscheduleBackgroundProcess辺りで実装済みなので、ビルドできなくなったらStartBackgroundFetchIfNeeded()自体を削除する感じかしらん。どうやらscheduleBackgroundProcess()はこの関数内からは呼び出してないみたいなので)
                    UIApplication.shared.setMinimumBackgroundFetchInterval(UIApplication.backgroundFetchIntervalNever)
                }
                return
            }
            var hour:TimeInterval = 60*60
            if hour < UIApplication.backgroundFetchIntervalMinimum {
                hour = UIApplication.backgroundFetchIntervalMinimum
            }
            if #available(iOS 13.0, macOS 11.0, *) {
                // shceduleBackgroundProcess() は applicationDidEnterBackground 側で仕込む必要があるぽいです
                //scheduleBackgroundProcess()
            }else{
                DispatchQueue.main.async {
                    UIApplication.shared.setMinimumBackgroundFetchInterval(hour)
                }
            }
        }
        #endif
    }
    func GetCurrentDownloadCount() -> Int {
        let userDefaults = UserDefaults.standard
        userDefaults.register(defaults: [DownloadCountKey : Int(0)])
        return userDefaults.integer(forKey: DownloadCountKey)
    }
    func SetCurrentDownloadCount(count:Int) {
        UserDefaults.standard.set(count, forKey: DownloadCountKey)
        #if !os(watchOS)
        DispatchQueue.main.async {
            if count <= 0 {
                UIApplication.shared.applicationIconBadgeNumber = -1
            }else{
                UIApplication.shared.applicationIconBadgeNumber = count
            }
        }
        #endif
    }
    @objc func ClearDownloadCountBadge() {
        SetCurrentDownloadCount(count: 0)
    }
    func GetAlreadyBackgroundFetchedNovelIDList() -> [String] {
        let userDefaults = UserDefaults.standard
        userDefaults.register(defaults: [AlreadyBackgroundFetchedNovelIDListKey: []])
        return userDefaults.stringArray(forKey: AlreadyBackgroundFetchedNovelIDListKey) ?? []
    }
    func AddNovelIDListToAlreadyBackgroundFetchedNovelIDList(novelIDArray:[String]) {
        var fetchedList = GetAlreadyBackgroundFetchedNovelIDList()
        for novelID in novelIDArray {
            if !fetchedList.contains(novelID) {
                fetchedList.append(novelID)
            }
        }
        UserDefaults.standard.setValue(fetchedList, forKey: AlreadyBackgroundFetchedNovelIDListKey)
    }
    func ClearAlreadyBackgroundFetchedNovelIDListKey() {
        UserDefaults.standard.setValue([] as [String], forKey: AlreadyBackgroundFetchedNovelIDListKey)
    }
    
    #if !os(watchOS)
    func DoBackgroundFetch(timeoutTimeInterval:TimeInterval, completion:((Int)->Void)?) {
        let startTime = Date()
        if GetCurrentQueuedNovelIDArray().count > 0 || StorySpeaker.shared.isPlayng {
            completion?(0)
            return
        }
        let fetchedNovelIDList = GetAlreadyBackgroundFetchedNovelIDList()
        var targetNovelIDList:[String] = []
        RealmUtil.RealmBlock { (realm) -> Void in
            guard let novelArray = RealmNovel.GetAllObjectsWith(realm: realm)?.filter("isNotNeedUpdateCheck = false") else {
                return
            }
            for novel in novelArray {
                if novel.type == .URL && !fetchedNovelIDList.contains(novel.novelID) {
                    targetNovelIDList.append(novel.novelID)
                }
            }
        }
        if targetNovelIDList.count <= 0 {
            ClearAlreadyBackgroundFetchedNovelIDListKey()
            completion?(0)
            return
        }
        
        self.downloadSuccessNovelIDSet.removeAll()
        self.downloadEndedNovelIDSet.removeAll()
        // 30秒で処理を終わらねばならないのでタイマを使います
        let deadlineTimeInterval = timeoutTimeInterval - (Date().timeIntervalSince1970 - startTime.timeIntervalSince1970)

        // バックグラウンドで動く時は並列で動作せず、たっぷり休養をとりながら動かすことにします
        let previousThrottleOverride = self.throttleOverride
        self.throttleOverride = NovelDownloadThrottleParameters(maxSimultaneousDownloadCount: 1, queueDelayTime: self.throttleSettings.criticalQueueDelayTime)
        // この処理は結構重いのでタイマの基準時間はこれよりも先にとっておきます
        self.addQueueArray(novelIDArray: targetNovelIDList)
        
        Timer.scheduledTimer(withTimeInterval: deadlineTimeInterval, repeats: false) { (timer) in
            self.downloadStop()
            // downloadStop() した後、ダウンロードが終了するまで3秒待ちます。
            Timer.scheduledTimer(withTimeInterval: 3.0, repeats: false){ (timer) in
                NovelDownloader.FlushAllWritePool()
                // 並列を戻します。
                self.throttleOverride = previousThrottleOverride
                let downloadEndedNovelIDArray = Array(self.downloadEndedNovelIDSet)
                self.AddNovelIDListToAlreadyBackgroundFetchedNovelIDList(novelIDArray: downloadEndedNovelIDArray)
                self.downloadEndedNovelIDSet.removeAll()
                HTTPCookieSyncTool.shared.Save()
                
                let novelIDArray = self.downloadSuccessNovelIDSet
                if novelIDArray.count <= 0 {
                    completion?(0)
                    return
                }
                let downloadSuccessTitle = String(format: NSLocalizedString("GlobalDataSingleton_NovelUpdateAlertBody", comment: "%d個の更新があります。"), novelIDArray.count)
                var novelTitleArray:[String] = []
                RealmUtil.RealmBlock { (realm) -> Void in
                    for novelID in novelIDArray {
                        guard let novel = RealmNovel.SearchNovelWith(realm: realm, novelID: novelID) else { continue }
                        novelTitleArray.append(novel.title)
                    }
                }
                let displayDownloadCount = self.GetCurrentDownloadCount() + novelIDArray.count
                self.SetCurrentDownloadCount(count: displayDownloadCount)
                DispatchQueue.main.async {
                    NiftyUtility.InvokeNotificationNow(title: downloadSuccessTitle, message: novelTitleArray.joined(separator: "\n"), badgeNumber: displayDownloadCount)
                }
                completion?(novelIDArray.count)
            }
        }
    }
    
    @objc func HandleBackgroundFetch(application:UIApplication, performFetchWithCompletionHandler:@escaping (UIBackgroundFetchResult) -> Void) {
        DispatchQueue.main.async {
            self.DoBackgroundFetch(timeoutTimeInterval: self.backgroundFetchDeadlineTimeInSec) { (successCount) in
                if successCount > 0 {
                    performFetchWithCompletionHandler(.newData)
                }else{
                    performFetchWithCompletionHandler(.noData)
                }
            }
        }
    }
    #endif
}
