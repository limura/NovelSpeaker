//
//  DownloadQueueHolder.swift
//  NovelSpeaker
//
//  Created by 飯村卓司 on 2019/05/22.
//  Copyright © 2019 IIMURA Takuji. All rights reserved.
//

import UIKit
import Darwin
import MachO
import RealmSwift
import CryptoKit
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

/// Allow-listed observations only. No URLs, chapter text, file paths or NSError userInfo.
struct NovelDownloadDiagnosticEvent: Codable, Equatable {
    let uptime: TimeInterval
    let at: Date
    let kind: String
    let numbers: [String: Int]
    let chapters: [Int]?
    let status: String?

    init(_ kind: String, _ numbers: [String: Int] = [:], chapters: [Int]? = nil, status: String? = nil,
         at: Date = Date(), uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        self.uptime = uptime
        self.at = at
        self.kind = kind
        self.numbers = numbers
        self.chapters = chapters
        self.status = status
    }
}

/// Tiny, device-only history of successful append commits. The lookup hash is used
/// as a file name only; it never becomes part of the attachment or the saved record.
final class NovelDownloadAppendHistory {
    struct ChapterRun: Codable, Equatable {
        let first: Int
        let last: Int
    }

    struct SavedUpdate: Codable, Equatable {
        let startedAt: Date
        let appBuild: String
        var lastCommittedAt: Date
        var start: NovelDownloadDiagnosticEvent?
        var end: NovelDownloadDiagnosticEvent?
        var addedChapterCount = 0
        var addedRanges: [ChapterRun] = []
        var omittedRangeCount = 0
        var recentCommits: [NovelDownloadDiagnosticEvent] = []
        var recentReadBacks: [NovelDownloadDiagnosticEvent]?

        mutating func add(_ chapters: [Int], at event: NovelDownloadDiagnosticEvent) {
            lastCommittedAt = event.at
            addedChapterCount += chapters.count
            let sorted = (addedRanges + chapters.map { ChapterRun(first: $0, last: $0) }).sorted { $0.first < $1.first }
            var merged: [ChapterRun] = []
            for range in sorted {
                if let tail = merged.last, range.first <= tail.last || (tail.last < Int.max && range.first == tail.last + 1) {
                    merged[merged.count - 1] = ChapterRun(first: tail.first, last: max(tail.last, range.last))
                } else {
                    merged.append(range)
                }
            }
            omittedRangeCount += max(0, merged.count - 128)
            addedRanges = Array(merged.suffix(128))
            recentCommits = Array((recentCommits + [event]).suffix(12))
        }
    }

    static let shared = NovelDownloadAppendHistory(directory: FileManager.default.urls(for: .cachesDirectory,
        in: .userDomainMask)[0].appendingPathComponent("NovelUpdateAppendDiagnostics-v1", isDirectory: true))
    private let directory: URL
    private let queue = DispatchQueue(label: "NovelDownloadAppendHistory", qos: .utility)
    private let maxAge: TimeInterval = 30 * 24 * 60 * 60
    private let maxFiles = 128

    init(directory: URL) { self.directory = directory }

    private func file(_ novelID: String) -> URL {
        let name = SHA256.hash(data: Data(novelID.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(name).appendingPathExtension("json")
    }

    func previous(novelID: String) -> SavedUpdate? {
        let location = file(novelID)
        return queue.sync {
            guard let bytes = try? Data(contentsOf: location),
                  let value = try? JSONDecoder().decode(SavedUpdate.self, from: bytes),
                  Date().timeIntervalSince(value.lastCommittedAt) <= maxAge else { return nil }
            return value
        }
    }

    func save(novelID: String, value: SavedUpdate) {
        let location = file(novelID)
        queue.async {
            let fm = FileManager.default
            do {
                if !fm.fileExists(atPath: self.directory.path) {
                    try fm.createDirectory(at: self.directory, withIntermediateDirectories: true)
                }
                let isNew = !fm.fileExists(atPath: location.path)
                try JSONEncoder().encode(value).write(to: location, options: .atomic)
                if isNew {
                    let recent = try fm.contentsOfDirectory(at: self.directory, includingPropertiesForKeys: [.contentModificationDateKey])
                        .filter { $0.pathExtension == "json" }
                        .compactMap { url in
                            (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate.map { (url, $0) }
                        }.sorted { $0.1 > $1.1 }
                    for (index, entry) in recent.enumerated() where index >= self.maxFiles || Date().timeIntervalSince(entry.1) > self.maxAge {
                        try? fm.removeItem(at: entry.0)
                    }
                }
            } catch {
                // A diagnostic file must never decide whether the novel update succeeds.
            }
        }
    }
}

final class NovelDownloadDiagnosticTrace {
    private static let receiveLock = NSLock()
    private static let receiveHistoryStart = ProcessInfo.processInfo.systemUptime
    private static var receives: [(String, NovelDownloadDiagnosticEvent)] = []
    private static var discardedReceives = 0
    private static let revisionSalt = Data(UUID().uuidString.utf8)

    /// Per-process comparison token. Not a reusable fingerprint of any novel's text.
    static func assetRevision(_ data: Data) -> Int {
        var digest = SHA256()
        digest.update(data: revisionSalt)
        digest.update(data: data)
        return digest.finalize().prefix(6).reduce(0) { ($0 << 8) | Int($1) }
    }

    private let lock = NSLock()
    private let startedAt = ProcessInfo.processInfo.systemUptime
    private var initial: NovelDownloadDiagnosticEvent?
    private var events: [NovelDownloadDiagnosticEvent] = []
    private var discarded = 0
    private var eventCounts: [String: Int] = [:]
    private var failureStack: [String]?
    private let startedDate = Date()
    private let history: NovelDownloadAppendHistory
    private var previousUpdate: NovelDownloadAppendHistory.SavedUpdate?
    private var savedCurrent: NovelDownloadAppendHistory.SavedUpdate?
    private var lastCheckpointUptime: TimeInterval?
    private var hasSelectedFirstSample = false
    static let maxSampleBytes = 2 * 1024 * 1024

    /// The first actual append is useful even when following a short novel.
    /// After that sample boundary crossings, not each chapter in the same bulk.
    func postCommitSampleStarts(added: [Int], writtenStarts: [Int]) -> Set<Int> {
        guard !added.isEmpty, let firstWritten = writtenStarts.first else { return [] }
        lock.lock()
        defer { lock.unlock() }
        let crossed = Set(added.lazy.filter(Self.isBoundaryChapter).map {
            RealmStoryBulk.CalcBulkChapterNumber(chapterNumber: $0) + 1
        })
        var selected = Set(writtenStarts.filter { crossed.contains($0) }.prefix(2))
        if !hasSelectedFirstSample {
            hasSelectedFirstSample = true
            if selected.isEmpty { selected.insert(firstWritten) }
        }
        return selected
    }

    static func isBoundaryChapter(_ chapter: Int) -> Bool {
        guard chapter > 0 else { return false }
        let count = RealmStoryBulk.bulkCount
        return chapter % count == 0 || (chapter - 1) % count == 0
    }

    init(history: NovelDownloadAppendHistory = .shared) {
        self.history = history
        _ = Self.receiveHistoryStart
    }

    /// Read the last attempt with actual additions before the new attempt can replace it.
    func loadPrevious(novelID: String) {
        let previous = history.previous(novelID: novelID)
        lock.lock()
        previousUpdate = previous
        lock.unlock()
    }

    func didCommit(novelID: String, added: [Int], pendingCount: Int,
                   writtenAssetCount: Int = 0, readBack: () -> [NovelDownloadDiagnosticEvent] = { [] }) {
        let committedAt = Date()
        let committedUptime = ProcessInfo.processInfo.systemUptime
        let reads = readBack()
        let event = NovelDownloadDiagnosticEvent("flushCommitted",
            ["pendingCount": pendingCount, "addedCount": added.count, "lastAdded": added.last ?? 0,
             "readBackSampleCount": reads.count, "readBackNotSampledCount": max(0, writtenAssetCount - reads.count)],
            chapters: Array(added.prefix(100)), at: committedAt, uptime: committedUptime)
        add(event)
        reads.forEach(add)
        guard !added.isEmpty else { return }
        lock.lock()
        var saved = savedCurrent ?? .init(startedAt: startedDate,
            appBuild: Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "",
            lastCommittedAt: event.at, start: initial)
        saved.add(added, at: event)
        let prior = saved.recentReadBacks ?? []
        saved.recentReadBacks = Array((prior + reads.map {
            // A comparison token is valid for this process only.
            .init("priorPostCommitReadBack", $0.numbers.filter { !["assetRevision", "expectedAssetRevision"].contains($0.key) },
                  chapters: $0.chapters, status: $0.status, at: $0.at, uptime: $0.uptime)
        }).suffix(12))
        savedCurrent = saved
        // Checkpoint the first commit and every bulk boundary immediately, otherwise
        // no more than once per five seconds. The completion paths save the final state.
        let atBoundary = added.contains { $0 % RealmStoryBulk.bulkCount == 0 }
        if (lastCheckpointUptime.map { event.uptime - $0 >= 5 } ?? true) || atBoundary {
            lastCheckpointUptime = event.uptime
            history.save(novelID: novelID, value: saved)
        }
        lock.unlock()
    }

    func saveCheckpoint(novelID: String, ending: String? = nil) {
        lock.lock()
        if let ending = ending { savedCurrent?.end = .init("updateEnd", status: ending) }
        if let saved = savedCurrent { history.save(novelID: novelID, value: saved) }
        lock.unlock()
    }

    func add(_ event: NovelDownloadDiagnosticEvent) {
        lock.lock()
        defer { lock.unlock() }
        eventCounts[event.kind, default: 0] += 1
        if event.kind == "updateStart" { initial = event; return }
        if events.count == 96 {
            events.removeFirst(16)
            discarded += 16
        }
        events.append(event)
    }

    func captureFailureStack() {
        let stack = Self.backtrace()
        lock.lock()
        if failureStack == nil { failureStack = stack }
        lock.unlock()
    }

    static func backtrace() -> [String] {
        Thread.callStackReturnAddresses.dropFirst().prefix(48).map { address in
            let pc = UInt(address.uint64Value)
            var info = Dl_info()
            guard let pointer = UnsafeRawPointer(bitPattern: pc),
                  dladdr(pointer, &info) != 0, let base = info.dli_fbase, let name = info.dli_fname else {
                return "pc=0x" + String(pc, radix: 16)
            }
            let image = String(cString: name).split(separator: "/").last.map(String.init) ?? "?"
            let symbol = info.dli_sname.map { " " + String(cString: $0) } ?? ""
            return "\(image)+0x\(String(pc &- UInt(bitPattern: base), radix: 16)) pc=0x\(String(pc, radix: 16))\(symbol)"
        }
    }

    /// Main binary UUID allows an image offset to be matched against the archived dSYM.
    static func executableUUID() -> String? {
        guard let header = _dyld_get_image_header(0), header.pointee.magic == MH_MAGIC_64 else { return nil }
        var position = UnsafeRawPointer(header).advanced(by: MemoryLayout<mach_header_64>.size)
        var remaining = Int(header.pointee.sizeofcmds)
        for _ in 0..<header.pointee.ncmds {
            guard remaining >= MemoryLayout<load_command>.size else { return nil }
            let command = position.load(as: load_command.self)
            let size = Int(command.cmdsize)
            guard size >= MemoryLayout<load_command>.size, size <= remaining else { return nil }
            if command.cmd == LC_UUID, size >= MemoryLayout<uuid_command>.size {
                return UUID(uuid: position.load(as: uuid_command.self).uuid).uuidString
            }
            position = position.advanced(by: size)
            remaining -= size
        }
        return nil
    }

    // Captures recent receipts even before the user taps Update; scoped to this process.
    // The internal work key is never encoded in the attachment.
    static func recordSyncEvent(novelID: String, event: NovelDownloadDiagnosticEvent) {
        _ = receiveHistoryStart
        receiveLock.lock()
        defer { receiveLock.unlock() }
        if receives.count == 2048 {
            receives.removeFirst(128)
            discardedReceives += 128
        }
        receives.append((novelID, event))
    }

    struct Snapshot: Codable, Equatable {
        let updateStartedAtUptime: TimeInterval?
        let start: NovelDownloadDiagnosticEvent?
        let events: [NovelDownloadDiagnosticEvent]
        let discardedUpdateEvents: Int
        let updateEventCounts: [String: Int]
        let cloudEvents: [NovelDownloadDiagnosticEvent]
        let cloudHistoryStartedAtUptime: TimeInterval
        let earliestRetainedCloudEventUptime: TimeInterval?
        let discardedGlobalCloudEvents: Int
        let omittedOlderMatchingCloudEvents: Int
        let failureBacktrace: [String]?
        let previousUpdateWithAdditions: NovelDownloadAppendHistory.SavedUpdate?
    }

    static func snapshot(novelID: String, trace: NovelDownloadDiagnosticTrace?) -> Snapshot {
        receiveLock.lock()
        let matching = receives.compactMap { $0.0 == novelID ? $0.1 : nil }
        let earliest = receives.first?.1.uptime
        let globalDiscarded = discardedReceives
        receiveLock.unlock()
        trace?.lock.lock()
        defer { trace?.lock.unlock() }
        return Snapshot(updateStartedAtUptime: trace?.startedAt, start: trace?.initial, events: trace?.events ?? [],
                        discardedUpdateEvents: trace?.discarded ?? 0, updateEventCounts: trace?.eventCounts ?? [:], cloudEvents: Array(matching.suffix(64)),
                        cloudHistoryStartedAtUptime: receiveHistoryStart, earliestRetainedCloudEventUptime: earliest,
                        discardedGlobalCloudEvents: globalDiscarded, omittedOlderMatchingCloudEvents: max(0, matching.count - 64),
                        failureBacktrace: trace?.failureStack, previousUpdateWithAdditions: trace?.previousUpdate)
    }
}

/// 更新を止めた瞬間の診断。添付用の項目を限定し、本文・URL・エラーの生文字列は持たない。
struct NovelDownloadWriteDiagnostic: Codable, Equatable {
    static let actionType = "mailNovelDownloadWriteDiagnostic"
    static let attachmentName = "novel-download-diagnostic.json"

    let formatVersion: Int
    let occurredAt: Date
    let appVersion: String
    let appBuild: String
    let osVersion: String
    let iCloudSyncEnabled: Bool
    let reason: String
    let chapter: Int?
    let firstChapterOfBulk: Int?
    let errorCode: Int?
    let backtrace: [String]?
    let evidence: NovelDownloadDiagnosticTrace.Snapshot?
    let system: [String: String]?

    init(error: Error, occurredAt: Date = Date(), novelID: String? = nil, trace: NovelDownloadDiagnosticTrace? = nil) {
        formatVersion = 2
        backtrace = NovelDownloadDiagnosticTrace.backtrace()
        evidence = novelID.map { NovelDownloadDiagnosticTrace.snapshot(novelID: $0, trace: trace) }
        let process = ProcessInfo.processInfo
        var machine = utsname()
        uname(&machine)
        let model = withUnsafeBytes(of: &machine.machine) {
            String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        var safeSystem = ["hardwareModel": model, "uptime": String(process.systemUptime),
                          "physicalMemoryBytes": String(process.physicalMemory),
                          "thermalState": String(process.thermalState.rawValue),
                          "mainThread": String(Thread.isMainThread),
                          "calendarTimeZoneOffsetSeconds": String(TimeZone.current.secondsFromGMT(for: occurredAt)),
                          "bulkCapacity": String(RealmStoryBulk.bulkCount)]
        if let size = try? FileManager.default.attributesOfFileSystem(forPath: NSHomeDirectory())[.systemFreeSize] as? NSNumber {
            safeSystem["freeDiskBytes"] = size.stringValue
        }
        #if !os(watchOS)
        safeSystem["lowPowerMode"] = String(process.isLowPowerModeEnabled)
        #endif
        safeSystem["executableUUID"] = NovelDownloadDiagnosticTrace.executableUUID()
        system = safeSystem
        self.occurredAt = occurredAt
        appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        appBuild = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
        osVersion = ProcessInfo.processInfo.operatingSystemVersionString
        iCloudSyncEnabled = RealmUtil.IsUseCloudRealm()

        let knownError = error as? RealmStoryBulk.DownloadWriteError
        errorCode = knownError == nil ? (error as NSError).code : nil
        switch knownError {
        case .unreadableBulk(let first):
            reason = "unreadableBulk"
            chapter = nil
            firstChapterOfBulk = first
        case .missingPredecessor(let previous):
            reason = "missingPredecessor"
            chapter = previous
            firstChapterOfBulk = nil
        case .assetWriteFailed(let first):
            reason = "assetWriteFailed"
            chapter = nil
            firstChapterOfBulk = first
        case .novelMissing:
            reason = "novelMissing"
            chapter = nil
            firstChapterOfBulk = nil
        case nil:
            reason = "storageError"
            chapter = nil
            firstChapterOfBulk = nil
        }
    }

    func attachment() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }

    func localDedupeKey(novelID: String) -> String {
        let fingerprint = SHA256.hash(data: Data(novelID.utf8)).map { String(format: "%02x", $0) }.joined()
        return "novel-chapter-write-diagnostic-v1|\(fingerprint)|\(appBuild)|\(iCloudSyncEnabled)|\(reason)|\(chapter ?? 0)|\(firstChapterOfBulk ?? 0)|\(errorCode ?? 0)"
    }

    /// 自作小説にも URL 形式の内部 ID がある。Web 小説の取り込み元 URL だけを使う。
    private static func webNovelURL(from value: String) -> String? {
        guard !value.hasPrefix(NovelSpeakerUtility.UserCreatedContentPrefix),
              var components = URLComponents(string: value),
              let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty else { return nil }
        components.user = nil
        components.password = nil
        return components.url?.absoluteString
    }

    func logAction(novelID: String) -> AppInformationLogAction? {
        guard let data = try? attachment() else { return nil }
        var payload = ["diagnostic": AnyCodable(String(decoding: data, as: UTF8.self))]
        if let url = Self.webNovelURL(from: novelID) {
            payload["novelURL"] = AnyCodable(url)
        }
        return AppInformationLogAction(
            title: NSLocalizedString("NovelDownloader_DiagnosticMail_Action", comment: ""),
            actionType: Self.actionType,
            payload: payload,
            helpText: NSLocalizedString("NovelDownloader_DiagnosticMail_Help", comment: ""))
    }

    static func mailBody(for action: AppInformationLogAction) -> String {
        let body = NSLocalizedString("NovelDownloader_DiagnosticMail_Body", comment: "")
        guard let value = action.payload["novelURL"]?.value as? String,
              let url = webNovelURL(from: value) else { return body }
        let label = NSLocalizedString("NovelDownloader_DiagnosticMail_NovelURL", comment: "作品URL：")
        return "\(body)\n\n\(label)\(url)"
    }

    static func from(action: AppInformationLogAction) -> Self? {
        guard action.actionType == actionType,
              let json = action.payload["diagnostic"]?.value as? String else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let diagnostic = try? decoder.decode(Self.self, from: Data(json.utf8)),
              (1...2).contains(diagnostic.formatVersion) else { return nil }
        return diagnostic
    }
}

// RealmStoryBulk を使う時に、Bulk で分割される分のStoryを「ちょうどよく」Writeするために write を保留するclass
class StoryBulkWritePool {
    let lock = NSLock()
    let novelID:String
    var storyArray:[Story] = []
    
    let diagnosticTrace: NovelDownloadDiagnosticTrace

    init(novelID:String, diagnosticTrace: NovelDownloadDiagnosticTrace = NovelDownloadDiagnosticTrace()) {
        self.novelID = novelID
        self.diagnosticTrace = diagnosticTrace
    }
    
    public func Flush() throws {
        lock.lock()
        defer { lock.unlock() }
        guard !storyArray.isEmpty else { return }
        let pending = storyArray.map(\.chapterNumber)
        diagnosticTrace.add(.init("flushStart", ["count": pending.count], chapters: Array(pending.prefix(100))))
        do {
            let realm = try RealmUtil.GetRealm()
            diagnosticTrace.add(.init("realmOpened"))
            var addedChapters: [Int] = []
            var writtenAssets: [RealmStoryBulk.DownloadAssetWrite] = []
            try RealmUtil.writeChecked(realm: realm) {
                guard let novel = RealmNovel.SearchNovelWith(realm: realm, novelID: novelID) else {
                    throw RealmStoryBulk.DownloadWriteError.novelMissing
                }
                diagnosticTrace.add(.init("novelAtWrite", ["recordedLastChapter": novel.lastChapterNumber ?? 0]))
                let added = try RealmStoryBulk.appendDownloadedStories(realm: realm, novelID: novelID,
                    stories: storyArray, observe: { event in
                        self.diagnosticTrace.add(event)
                        if ["missingPredecessor", "bulkReadFailed", "assetWriteFailed"].contains(event.kind) {
                            self.diagnosticTrace.captureFailureStack()
                        }
                    }, noteWrite: { writtenAssets.append($0) })
                if let lastStory = added.last {
                    if lastStory.chapterNumber > (novel.lastChapterNumber ?? 0) {
                        novel.m_lastChapterStoryID = lastStory.storyID
                    }
                    novel.lastDownloadDate = max(novel.lastDownloadDate, lastStory.downloadDate)
                    novel.AppendDownloadDate(realm: realm, dateArray: added.map { $0.downloadDate })
                }
                addedChapters = added.map(\.chapterNumber)
                self.diagnosticTrace.add(.init("realmTransactionPrepared", ["added": added.count]))
            }
            let sampleStarts = diagnosticTrace.postCommitSampleStarts(added: addedChapters, writtenStarts: writtenAssets.map(\.first))
            diagnosticTrace.didCommit(novelID: novelID, added: addedChapters, pendingCount: pending.count,
                                      writtenAssetCount: writtenAssets.count) {
                writtenAssets.filter { sampleStarts.contains($0.first) }
                    .map { $0.readBack(realm: realm, novelID: self.novelID) }
            }
        } catch {
            let failure = error as NSError
            let family: String
            switch failure.domain {
            case NSCocoaErrorDomain: family = "cocoa"
            case NSPOSIXErrorDomain: family = "posix"
            case "io.realm", "io.realm.object-server": family = "realm"
            default: family = "other"
            }
            diagnosticTrace.add(.init("flushFailed", ["code": failure.code], status: family))
            diagnosticTrace.captureFailureStack()
            throw error
        }
        storyArray.removeAll()
    }

    public func AddStory(story:Story) throws {
        lock.lock()
        storyArray.append(story)
        let storyArrayCount = storyArray.count
        lock.unlock()
        let chapterNumber = story.chapterNumber
        let maxLength = RealmStoryBulk.bulkCount - ((chapterNumber - 1) % RealmStoryBulk.bulkCount)
        let downloaders = NovelDownloadQueue.shared.currentDownloadingNovelCount
        let single = downloaders <= 1
        let atThreshold = storyArrayCount >= maxLength
        let readingThisNovel = !single && !atThreshold && RealmStoryBulk.StoryIDToNovelID(storyID: StorySpeaker.shared.storyID) == novelID
        diagnosticTrace.add(.init("buffered", ["chapter": chapterNumber, "count": storyArrayCount,
            "limit": maxLength, "activeDownloads": downloaders],
            status: single ? "singleDownload" : atThreshold ? "threshold" : readingThisNovel ? "currentReadingNovel" : "waiting"))
        if single || atThreshold || readingThisNovel { try Flush() }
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
        defer { writePoolLock.unlock() }
        for (novelID, pool) in writePool {
            do { try pool.Flush() }
            catch { reportWriteFailure(error, novelID: novelID, trace: pool.diagnosticTrace) }
        }
        writePool.removeAll()
    }
    static let writePoolLock = NSLock()
    static func addWritePool(novelID:String, story:Story, trace: NovelDownloadDiagnosticTrace) throws {
        writePoolLock.lock()
        defer { writePoolLock.unlock() }
        let pool = writePool[novelID] ?? StoryBulkWritePool(novelID: novelID, diagnosticTrace: trace)
        do {
            try pool.AddStory(story: story)
            writePool[novelID] = pool
        } catch {
            writePool.removeValue(forKey: novelID)
            throw error
        }
    }
    @discardableResult
    static func flushWritePool(novelID:String) -> Error? {
        writePoolLock.lock()
        defer { writePoolLock.unlock() }
        do {
            try writePool.removeValue(forKey: novelID)?.Flush()
            return nil
        } catch {
            return error
        }
    }

    @discardableResult
    static func reportWriteFailure(_ error: Error, novelID: String, trace: NovelDownloadDiagnosticTrace? = nil) -> String {
        let message = NSLocalizedString("NovelDownloader_ChapterWriteStopped", comment: "小説の本文を安全に保存できなかったため、更新を中止しました。")
        BehaviorLogger.AddLogSimple(description: "\(message) (novelID: \(novelID), error: \(error))")
        trace?.saveCheckpoint(novelID: novelID, ending: "writeFailed")
        let diagnostic = NovelDownloadWriteDiagnostic(error: error, novelID: novelID, trace: trace)
        let key = diagnostic.localDedupeKey(novelID: novelID)
        AppInformationLogger.AddLogWithStruct(message: message,
            appendix: ["novelID": AnyCodable(novelID), "reason": AnyCodable(String(describing: error))],
            isForDebug: false, dedupeKey: key, actions: diagnostic.logAction(novelID: novelID).map { [$0] }, replaceActionsOnDeduplication: true)
        return message
    }

    static func startDownload(novelID:String, fetcher:StoryFetcher, currentState:StoryState? = nil, chapterNumber:Int = 0, downloadCount:Int = 0, trace: NovelDownloadDiagnosticTrace = NovelDownloadDiagnosticTrace(), successAction:@escaping ((_ novelID:String, _ downloadCount:Int)->Void), failedAction:@escaping ((_ novelID: String, _ downloadCount:Int, _ errorDescription:String)->Void)) {
        BehaviorLogger.AddLogSimple(description: "startDownload: \(novelID), chapter: \(chapterNumber)")
        if downloadCount == 0 {
            trace.loadPrevious(novelID: novelID)
        }
        func failWrite(_ error: Error) {
            failedAction(novelID, 0, reportWriteFailure(error, novelID: novelID, trace: trace))
        }
        func flushBeforeCompletion() -> Bool {
            guard let error = flushWritePool(novelID: novelID) else { return true }
            failWrite(error)
            return false
        }
        func finish(_ count: Int, reconcile: Bool = true) {
            guard flushBeforeCompletion() else { return }
            if reconcile {
                // 欠番の後ろに保存済みの章があり、新規保存が手前で終わった場合も末尾を揃える。
                RealmUtil.RealmBlock { realm in
                    NovelSpeakerUtility.CheckAndRecoverStoryCountWith(realm: realm, novelID: novelID)
                }
            }
            trace.saveCheckpoint(novelID: novelID, ending: reconcile ? "finished" : "stopped")
            successAction(novelID, count)
        }
        if isDownloadStop {
            finish(0, reconcile: false)
            return
        }
        if downloadCount > NovelDownloader.maxCount {
            finish(downloadCount)
            return
        }
        func failedSearchNovel(hint:String) {
            guard flushBeforeCompletion() else { return }
            let msg = NSLocalizedString("NovelDownloader_InvalidNovelID", comment: "小説のダウンロードに失敗しました。") + "\n(novelID: \(novelID), hint: \(hint))"
            BehaviorLogger.AddLogSimple(description: msg)
            trace.saveCheckpoint(novelID: novelID, ending: "novelLookupFailed")
            failedAction(novelID, 0, msg)
        }
        var lastChapter: Story?
        if chapterNumber == 0 {
            let resume = RealmUtil.RealmBlock { realm -> (Bool, Story?, Int?) in
                guard let novel = RealmNovel.SearchNovelWith(realm: realm, novelID: novelID) else { return (false, nil, nil) }
                let status = RealmStoryBulk.AnalyzeStorySequenceFor(realm: realm, novelID: novelID, observe: trace.add)
                trace.add(.init("updateStart", ["continuousLast": status.continuousLastStory?.chapterNumber ?? 0,
                    "lastInScannedBulks": status.lastChapterNumber, "scannedStoryCount": status.count,
                    "recordedLastChapter": novel.lastChapterNumber ?? 0, "unreadableBulkFirst": status.unreadableBulkFirstChapter ?? 0]))
                return (true, status.continuousLastStory, status.unreadableBulkFirstChapter)
            }
            guard resume.0 else {
                failedSearchNovel(hint: "SearchNovelWith() failed.")
                return
            }
            if let firstChapter = resume.2 {
                trace.captureFailureStack()
                failWrite(RealmStoryBulk.DownloadWriteError.unreadableBulk(firstChapter: firstChapter))
                return
            }
            lastChapter = resume.1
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
            if nextChapter != chapterNumber {
                trace.add(.init("skipStoredRange", ["from": chapterNumber, "through": nextChapter]))
            }
            chapterNumber = nextChapter
            state = updatedState
        }
        fetcher.novelIDForImportSetting = novelID
        let fetchStarted = ProcessInfo.processInfo.systemUptime
        let requestedURL = state.firstPageLink ?? state.nextUrl ?? state.url
        trace.add(.init("fetchStart", ["chapter": chapterNumber, "steps": downloadCount]))
        var lookupStatus: String?
        func isStored(_ realm: Realm) -> Bool {
            RealmStoryBulk.SearchStoryWith(realm: realm, novelID: novelID, chapterNumber: chapterNumber,
                onLookup: { lookupStatus = $0 }) != nil
        }
        fetcher.FetchNext(currentState: state, successAction: { (state) in
            if isDownloadStop {
                finish(0, reconcile: false)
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
                let fetchInfo = ["chapter": chapterNumber,
                    "elapsedMs": Int((ProcessInfo.processInfo.systemUptime - fetchStarted) * 1000),
                    "hasNext": state.IsNextAlive ? 1 : 0, "fallbackSiteInfo": state.isDecodedByFallbackSiteInfo ? 1 : 0,
                    "headless": state.isNeedHeadless ? 1 : 0, "hasFirstPageLink": state.firstPageLink == nil ? 0 : 1,
                    "responseURLChanged": requestedURL == state.url ? 0 : 1,
                    "nextPointsToSamePage": state.nextUrl == state.url ? 1 : 0]
                trace.add(.init("fetchReturned", fetchInfo,
                    status: state.content.map { $0.isEmpty ? "emptyBody" : "bodyFound" } ?? "noBody"))
                if let content = state.content {
                    //print("NDMCT: FetchNext chapter=\(chapterNumber) hasContent=\(content.count) exists=\(RealmStoryBulk.SearchStoryWith(realm: realm, novelID: novelID, chapterNumber: chapterNumber) != nil)")
                    if content.count <= 0 {
                        // 登録できそうな章ではあったけれど内容が無い場合は登録しません。
                        // その場合は nextChapterNumber が増えることもありません。
                    } else if isStored(realm) {
                        // 既に存在する章だったようなので読み飛ばします
                        trace.add(.init("alreadyStored", ["chapter": chapterNumber], status: lookupStatus))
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
                        trace.add(.init("notAlreadyStored", ["chapter": chapterNumber], status: lookupStatus))
                        do { try addWritePool(novelID: novelID, story: story, trace: trace) }
                        catch { failWrite(error); return }
                        nextChapterNumber += 1
                    }
                } else {
                    // content が無い(何も取り込めなかった)場合は読み飛ばします
                    print("story \(chapterNumber) not add queue (no content)")
                    nextChapterNumber += 1
                }
                if !state.IsNextAlive {
                    //print("NovelDownloader.startDownload() IsNextAlive is false quit. \(state.url.absoluteString)")
                    finish(downloadCount)
                    return
                }
                if let nextUrl = state.nextUrl, nextUrl == state.url {
                    //print("NovelDownloader.startDownload() IsNextAlive is true, but nextUrl is same current URL. then quit: \(state.url.absoluteString)")
                    finish(downloadCount)
                    return
                }
                if let firstPageLink = state.firstPageLink, firstPageLink == state.url {
                    //print("NovelDownloader.startDownload() IsNextAlive is true, but firstPageLink is same current URL. then quit: \(state.url.absoluteString)")
                    finish(downloadCount)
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
                    startDownload(novelID: novelID, fetcher: fetcher, currentState: state.CreateNextState(), chapterNumber: nextChapterNumber, downloadCount: downloadCount + 1, trace: trace, successAction: successAction, failedAction: failedAction)
                })
            }
        }) { (url, errorString) in
            trace.add(.init("fetchFailed", ["chapter": chapterNumber,
                "elapsedMs": Int((ProcessInfo.processInfo.systemUptime - fetchStarted) * 1000)]))
            guard flushBeforeCompletion() else { return }
            trace.saveCheckpoint(novelID: novelID, ending: "fetchFailed")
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
