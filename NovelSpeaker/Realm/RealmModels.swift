//
//  RealmModels.swift
//
//  Created by 飯村卓司 on 2019/04/14.
//  Copyright © 2019 limura products. All rights reserved.
//

import Foundation
import RealmSwift
import IceCream
import CloudKit
import UIKit
import AVFoundation

final class MemoryTraceLogger {
    static let isEnabled = false
    private static let queue = DispatchQueue(label: "com.limuraproducts.novelspeaker.memorytrace")
    private static let formatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private static let logFileSizeLimit = 8 * 1024 * 1024

    private static func logFileURL() -> URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?.appendingPathComponent("NovelSpeakerMemoryTrace.log")
    }

    private static func ensureLogFileIfNeeded(url: URL) {
        if FileManager.default.fileExists(atPath: url.path) == false {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        if let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
           let fileSize = attributes[.size] as? NSNumber,
           fileSize.intValue > logFileSizeLimit {
            try? Data().write(to: url, options: .atomic)
        }
    }

    static func Add(_ message: String) {
        guard isEnabled, let url = logFileURL() else { return }
        queue.async {
            ensureLogFileIfNeeded(url: url)
            let timestamp = formatter.string(from: Date())
            let line = "\(timestamp) \(message)\n"
            guard let data = line.data(using: .utf8),
                  let handle = try? FileHandle(forWritingTo: url) else { return }
            defer { try? handle.close() }
            do {
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
            } catch {
                return
            }
        }
    }
    
    // MARK: - 追加メソッド

    /// 1. プログラム内から内容を文字列として読み出す
    /// queueを使用するため、結果はコールバックで返します
    static func loadLogString(completion: @escaping (String?) -> Void) {
        guard let url = logFileURL() else {
            completion(nil)
            return
        }
        queue.async {
            let content = try? String(contentsOf: url, encoding: .utf8)
            DispatchQueue.main.async {
                completion(content)
            }
        }
    }

    /// 2. ファイルとして取り出す（URLを取得する）
    /// 書き込みキューの処理を待ってからURLを返すことで、最新の状態を保証します
    static func getLogFileURL(completion: @escaping (URL?) -> Void) {
        guard let url = logFileURL() else {
            completion(nil)
            return
        }
        // 現在キューに溜まっている書き込み処理が終わった後に実行される
        queue.async {
            DispatchQueue.main.async {
                completion(url)
            }
        }
    }
}

@objc class RealmUtil : NSObject {
    // 18 -> 19: RealmGlobalState に scrollFollowSuspendSecond /
    //            speechViewBottomButtonSettingArrayData /
    //            isSpeechViewBottomButtonOverlapsChapterBar を追加した。
    //            メンバの「追加」だけなのでデータ変換は不要(MigrateFunc への追記も不要)だが、
    //            schemaVersion を上げないと既存の Realm が開けなくなる。
    // 21 -> 22: RealmSpeechModSetting に voicevoxWordType を追加した。
    //            VOICEVOX ユーザー辞書へ登録する品詞を指定できるようにするため。
    // 20 -> 21: RealmSpeechModSetting に voicevoxPronunciation / voicevoxAccentType /
    //            voicevoxWordPriority を追加した。VOICEVOX 本体のユーザー辞書へ登録して
    //            アクセントまで指定できるようにするため(置換ではアクセントを変えられない)。
    //            メンバの「追加」だけなのでデータ変換は不要。
    // 19 -> 20: RealmSpeechModSetting に targetSpeechEngineTypeArray を追加した。
    //            「この読み替えをどの音声合成に適用するか」を、推測ではなくデータで持つため。
    //            メンバの「追加」だけなのでデータ変換は不要(MigrateFunc への追記も不要)だが、
    //            schemaVersion を上げないと既存の Realm が開けなくなる。
    //            なお、この項目を知らない古いバージョンの端末が同じ iCloud に繋がっていると、
    //            そちらが書き戻した時に中身が消える事がありうる。
    //            消えても「空 = 未指定」となって従来どおりの推測に落ちるだけで、
    //            読み替えが効かなくなったりはしない(次に編集または上書き登録すれば戻る)。
    // 22 -> 23: additive manual dialogue person / assignment models.
    // 23 -> 24: immutable-UUID Irodori voice assets; originals remain local files.
    // 24 -> 25: additive speaker displayName; legacy primary keys and references stay unchanged.
    // 25 -> 26: optional per-setting Irodori system fallback; empty preserves existing behavior.
    // 26 -> 27: additive character aliases; empty JSON is serialized even when clearing cloud aliases.
    // 36 -> 37: additive chapter assignment snapshot table. Old rows are untouched.
    // 37 -> 38: drop the retired device-local automatic-application Undo journal.
    static let currentSchemaVersion : UInt64 = 43
    // Fixed chapter assignments add an independent record type; older
    // releases may ignore that unpublished feature without losing ordinary sync.
    static let cloudCompatibleSchemaVersion:UInt64 = 31
    static let deleteRealmIfMigrationNeeded: Bool = false
    static let CKContainerIdentifier = "iCloud.com.limuraproducts.novelspeaker"

    static var syncEngine: SyncEngine? = nil
    static let lock = NSLock()
    
    static var writeCount = 0
    static let writeCountPullInterval = 1000 // realm.write を何回したら pull するか

    static func Migrate_0_To_1(migration:Migration, oldSchemaVersion:UInt64) {
    }
    static func Migrate_1_To_2(migration:Migration, oldSchemaVersion:UInt64) {
        migration.enumerateObjects(ofType: RealmSpeechModSetting.className()) { (oldObject, newObject) in
            //guard let oldObject = oldObject, let newObject = newObject else { return }
            //guard let before = oldObject["before"] as? String else { return }
            //newObject["beforeBefore"] = before
        }
    }
    static func Migrate_Novel_LikeLevelTo_GlobalState_NovelLikeOrder(migration:Migration, oldSchemaVersion:UInt64) {
        /*
         RealmNovel.likeLevel で保存していた「お気に入り度合い」を、
         RealmGlobalState.novelLikeOrder:List<String> に保存するようにします。
         */
        struct likeLevelData {
            let novelID:String
            let likeLevel:Int
        }
        var oldLikeData:[likeLevelData] = []
        migration.enumerateObjects(ofType: RealmNovel.className()) { (oldObject, newObject) in
            guard let oldObject = oldObject, let likeLevel = oldObject["likeLevel"] as? Int, likeLevel > 0, let novelID = oldObject["novelID"] as? String else { return }
            oldLikeData.append(likeLevelData(novelID: novelID, likeLevel: likeLevel))
        }
        let novelLikeOrderArray = oldLikeData.sorted { (a, b) -> Bool in
            a.likeLevel > b.likeLevel
        }.map({$0.novelID})
        migration.enumerateObjects(ofType: RealmGlobalState.className()) { (oldObject, newObject) in
            guard let newObject = newObject else { return }
            let newNovelLikeOrder = List<String>()
            newNovelLikeOrder.removeAll()
            newNovelLikeOrder.append(objectsIn: novelLikeOrderArray)
            newObject["novelLikeOrder"] = newNovelLikeOrder
        }
    }
    static func Migrate_3_To_4(migration:Migration, oldSchemaVersion:UInt64) {
        Migrate_Novel_LikeLevelTo_GlobalState_NovelLikeOrder(migration: migration, oldSchemaVersion: oldSchemaVersion)
    }
    static func Migrate_4_To_5(migration:Migration, oldSchemaVersion:UInt64) {
        migration.enumerateObjects(ofType: RealmGlobalState.className()) { (oldObject, newObject) in
            newObject?["isAnnounceAtRepatSpeechTime"] = true
        }
    }
    static func Migrate_5_To_6(migration:Migration, oldSchemaVersion:UInt64) {
        migration.enumerateObjects(ofType: RealmDisplaySetting.className()) { (oldObject, newObject) in
            newObject?["lineSpacing"] = Float(26.0)
        }
    }
    static func Migrate_6_To_7(migration:Migration, oldSchemaVersion:UInt64) {
        migration.enumerateObjects(ofType: RealmGlobalState.className()) { (oldObject, newObject) in
            newObject?["isEnableSwipeOnStoryView"] = true
        }
    }
    static func Migrate_7_To_8(migration:Migration, oldSchemaVersion:UInt64) {
        migration.enumerateObjects(ofType: RealmGlobalState.className()) { (oldObject, newObject) in
            newObject?["isDisableNarouRuby"] = false
        }
    }
    static func Migrate_8_To_9(migration:Migration, oldSchemaVersion:UInt64) {
        migration.enumerateObjects(ofType: RealmDisplaySetting.className()) { (oldObject, newObject) in
            newObject?["m_ViewType"] = RealmDisplaySetting.ViewType.normal.rawValue
        }
    }
    static func Migrate_9_To_10(migration:Migration, oldSchemaVersion:UInt64) {
        migration.enumerateObjects(ofType: RealmGlobalState.className()) { (oldObject, newObject) in
            newObject?["m_repeatSpeechLoopType"] = RepeatSpeechLoopType.normal.rawValue
        }
    }
    static func Migrate_10_To_11(migration:Migration, oldSchemaVersion:UInt64) {
        migration.enumerateObjects(ofType: RealmGlobalState.className()) { (oldObject, newObject) in
            newObject?["isNeedDisableIdleTimerWhenSpeechTime"] = false
        }
    }
    static func Migrate_12_To_13(migration:Migration, oldSchemaVersion:UInt64) {
        migration.enumerateObjects(ofType: RealmGlobalState.className()) { (oldObject, newObject) in
            newObject?["likeButtonDialogType"] = LikeButtonDialogType.noDialog.rawValue
        }
    }
    static func Migrate_15_To_16(migration:Migration, oldSchemaVersion:UInt64) {
        migration.enumerateObjects(ofType: RealmGlobalState.className()) { (oldObject, newObject) in
            newObject?["isDynamicNovelDownloadThrottleEnabled"] = true
            newObject?["baseMaxConcurrentNovelDownloadCount"] = 5
        }
    }
    static func Migrate_17_To_18(migration:Migration, oldSchemaVersion:UInt64) {
        migration.enumerateObjects(ofType: RealmNovelImportSetting.className()) { (oldObject, newObject) in
            guard let oldObject = oldObject, let newObject = newObject, let oldID = oldObject["id"] as? String else { return }
            if oldID.hasPrefix("site:") || oldID.hasPrefix("novel:") {
                newObject["siteInfoId"] = oldObject["siteInfoId"] as? String ?? ""
                return
            }
            newObject["id"] = RealmNovelImportSetting.CreateUniqueID(scopeType: .site, siteInfoId: oldID, novelID: nil)
            newObject["m_scopeType"] = RealmNovelImportSetting.ScopeType.site.rawValue
            newObject["siteInfoId"] = oldID
            newObject["novelID"] = ""
        }
    }

    // メンバを「追加」しただけの場合、既存の Realm では新しいメンバに
    // Swift 側で書いた初期値ではなく 0 や false が入った状態になる。
    // scrollFollowSuspendSecond は 0 が「機能を使わない」の意味になってしまい、
    // 既存ユーザだけこの機能が無効の状態で始まってしまうため、明示的に既定値を入れておく。
    static func Migrate_18_To_19(migration:Migration, oldSchemaVersion:UInt64) {
        migration.enumerateObjects(ofType: RealmGlobalState.className()) { (oldObject, newObject) in
            guard let newObject = newObject else { return }
            newObject["scrollFollowSuspendSecond"] = RealmGlobalState.scrollFollowSuspendSecondDefault
        }
    }

    static func MigrateFunc(migration:Migration, oldSchemaVersion:UInt64) {
        // Remove only the retired device-local Undo ledger, not the
        // ordinary people/assignments or the active direct-run cursor.
        if oldSchemaVersion < 40,
           migration.oldSchema.objectSchema.contains(where:{$0.className == "RealmManualDialogueAIPhaseReceipt"}),
           migration.newSchema.objectSchema.contains(where:{$0.className == RealmManualDialogueDirectCursor.className()}) {
            migration.enumerateObjects(ofType:"RealmManualDialogueAIPhaseReceipt") { old,_ in
                guard let old,old["disposition"] as? String == "direct-progress",
                      let novelID=old["novelID"] as? String,!novelID.isEmpty,
                      old["id"] as? String == "direct-progress:"+AIAnalysisSnapshot.digest(novelID),
                      let runID=old["runID"] as? String,UUID(uuidString:runID) != nil,
                      let chapter=old["chapter"] as? Int,let phase=old["phase"] as? String,
                      let hash=old["contentHash"] as? String,let rule=old["ruleIdentity"] as? String else{return}
                _ = migration.create(RealmManualDialogueDirectCursor.className(),value:[
                    "novelID":novelID,"runID":runID,"chapter":chapter,"phase":phase,"contentHash":hash,"ruleIdentity":rule
                ])
            }
        }
        if oldSchemaVersion < 41 {
            let person = RealmManualDialoguePerson.className()
            if let prior = migration.oldSchema.objectSchema.first(where: {$0.className == person}),
               prior.properties.contains(where: {$0.name == "aiReviewState"}),
               migration.newSchema.objectSchema.contains(where: {$0.className == person}) {
                migration.enumerateObjects(ofType:person) { old,new in
                    guard let state=old?["aiReviewState"] as? String,
                          ["pending","rejected"].contains(state),let new else{return}
                    migration.delete(new)
                }
            }
            let chapter = RealmManualDialogueChapterAssignments.className()
            if migration.oldSchema.objectSchema.contains(where: {$0.className == chapter}),
               migration.newSchema.objectSchema.contains(where: {$0.className == chapter}) {
                migration.enumerateObjects(ofType:chapter) { old,new in
                    guard let data=old?["payload"] as? Data,
                          let clean=FixedChapterDialogueAssignments.withoutRetiredReview(data) else{return}
                    new?["payload"]=clean
                }
            }
        }
        if oldSchemaVersion < 30,
           let old = migration.oldSchema.objectSchema.first(where: { $0.className == RealmManualDialoguePerson.className() }),
           !old.properties.contains(where: { $0.name == "avatarStyleJSON" }) {
            migration.enumerateObjects(ofType: RealmManualDialoguePerson.className()) { _, new in new?["avatarStyleJSON"] = "" }
        }
        if oldSchemaVersion < 39 {
            let person = RealmManualDialoguePerson.className()
            if let old = migration.oldSchema.objectSchema.first(where: {$0.className == person}),
               old.properties.contains(where: {$0.name == "aliasesJSON"}),
               migration.newSchema.objectSchema.contains(where: {$0.className == person}) {
                migration.enumerateObjects(ofType: person) { old, new in
                    guard let raw = old?["aliasesJSON"] as? String,
                          let name = old?["name"] as? String,
                          let aliases = try? CharacterAliases.decode(raw, canonical: name) else { return }
                    new?["aliases"] = aliases
                }
            }
        }
        if oldSchemaVersion == 0 {
            Migrate_0_To_1(migration: migration, oldSchemaVersion: oldSchemaVersion)
        }
        if oldSchemaVersion <= 1 {
            Migrate_1_To_2(migration: migration, oldSchemaVersion: oldSchemaVersion)
        }
        if oldSchemaVersion <= 3 {
            Migrate_3_To_4(migration: migration, oldSchemaVersion: oldSchemaVersion)
        }
        if oldSchemaVersion <= 4 {
            Migrate_4_To_5(migration: migration, oldSchemaVersion: oldSchemaVersion)
        }
        if oldSchemaVersion <= 5 {
            Migrate_5_To_6(migration: migration, oldSchemaVersion: oldSchemaVersion)
        }
        if oldSchemaVersion <= 6 {
            Migrate_6_To_7(migration: migration, oldSchemaVersion: oldSchemaVersion)
        }
        if oldSchemaVersion <= 7 {
            Migrate_7_To_8(migration: migration, oldSchemaVersion: oldSchemaVersion)
        }
        if oldSchemaVersion <= 8 {
            Migrate_8_To_9(migration: migration, oldSchemaVersion: oldSchemaVersion)
        }
        if oldSchemaVersion <= 9 {
            Migrate_9_To_10(migration: migration, oldSchemaVersion: oldSchemaVersion)
        }
        if oldSchemaVersion <= 10 {
            Migrate_10_To_11(migration: migration, oldSchemaVersion: oldSchemaVersion)
        }
        if oldSchemaVersion <= 12 {
            Migrate_12_To_13(migration: migration, oldSchemaVersion: oldSchemaVersion)
        }
        if oldSchemaVersion <= 15 {
            Migrate_15_To_16(migration: migration, oldSchemaVersion: oldSchemaVersion)
        }
        if oldSchemaVersion <= 17 {
            Migrate_17_To_18(migration: migration, oldSchemaVersion: oldSchemaVersion)
        }
        if oldSchemaVersion <= 18 {
            Migrate_18_To_19(migration: migration, oldSchemaVersion: oldSchemaVersion)
        }
    }
    
    static func GetLocalRealmFilePath() -> URL? {
        let fileManager = FileManager.default
        do {
            let directory = try fileManager.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            return directory.appendingPathComponent("local.realm")
        }catch{
            return nil
        }
    }
    enum CloudEnableBlock:Error,Equatable {case localReviewData,unreadableLocalStore}
    enum CloudEnableResult:Equatable {case committed,blocked(CloudEnableBlock)}
    static func localCloudEnableBlock(realm:Realm)->CloudEnableBlock? {
        do {try ManualDialogueStore.requireNoLocalAIReviewBeforeCopy(realm);return nil}
        catch{return .localReviewData}
    }
    static func cloudEnableBlock()->CloudEnableBlock? {
        guard let path=GetLocalRealmFilePath() else{return .unreadableLocalStore}
        guard FileManager.default.fileExists(atPath:path.path) else{return nil}
        guard let realm=try? GetLocalRealm() else{return .unreadableLocalStore}
        return localCloudEnableBlock(realm:realm)
    }
    static func canLeaveLocalRealm()->Bool {cloudEnableBlock()==nil}
    /// All settings/observer/file mutations are behind the same final check.
    static func commitCloudEnable(preflight:()->CloudEnableBlock?,commit:()->Void)->CloudEnableResult {
        if let reason=preflight(){return .blocked(reason)}
        commit();return .committed
    }
    @objc static func RemoveLocalRealmFile() {
        guard canLeaveLocalRealm() else{return}
        if let path = GetLocalRealmFilePath() {
            let fileManager = FileManager.default
            do {
                try fileManager.removeItem(at: path)
            }catch{
                print("file \(path.absoluteString) remove failed.")
            }
        }
    }
    static func GetLocalRealmConfiguration() -> Realm.Configuration {
        return Realm.Configuration(
            fileURL: GetLocalRealmFilePath(),
            schemaVersion: currentSchemaVersion,
            migrationBlock: MigrateFunc,
            deleteRealmIfMigrationNeeded: deleteRealmIfMigrationNeeded,
            shouldCompactOnLaunch: { (totalBytes, usedBytes) in
                return totalBytes * 2 < usedBytes
        })
    }
    static func GetLocalRealm(queue:DispatchQueue? = nil) throws -> Realm {
        lock.lock()
        defer {
            lock.unlock()
        }
        let config = GetLocalRealmConfiguration()
        let realm = try Realm(configuration: config, queue: queue)
        return realm
    }
    static func GetCloudRealmFilePath() -> URL? {
        let fileManager = FileManager.default
        do {
            let directory = try fileManager.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            return directory.appendingPathComponent("cloud.realm")
        }catch{
            return nil
        }
    }
    @objc static func RemoveCloudRealmFile() {
        // 注意：
        // Cloud側(というかIceCream側)は、SyncEngine に渡している
        // Realm object を消さないと、同じデータに対する Realm object が
        // 複数存在することになってしまうため、
        // ここで実態や参照を消しても SyncEngine 側は古いものを参照してしまう。
        // ということで、これを使う場合は強制終了させる必要があるかも。
        if let path = GetCloudRealmFilePath() {
            let fileManager = FileManager.default
            do {
                if fileManager.fileExists(atPath: path.path) {
                    try fileManager.removeItem(at: path)
                }
                SyncObject<RealmStoryBulk, Object, Object, Object>.resetProtectedAssetWrites(for: RealmStoryBulk.self)
            }catch{
                print("file \(path.absoluteString) remove failed.")
            }
        }
    }
    static func ClearCloudRealmModels() {
        // とりあえず中身を消す
        do {
            let realm = try GetCloudRealm()
            try realm.write {
                for obj in realm.objects(RealmCloudVersionChecker.self) {
                    obj.isDeleted = true
                }
                for obj in realm.objects(RealmNovel.self) {
                    obj.isDeleted = true
                }
                for obj in realm.objects(RealmSpeechModSetting.self) {
                    obj.isDeleted = true
                }
                for obj in realm.objects(RealmSpeechWaitConfig.self) {
                    obj.isDeleted = true
                }
                for obj in realm.objects(RealmSpeakerSetting.self) {
                    obj.isDeleted = true
                }
                for obj in realm.objects(RealmManualDialoguePerson.self) { obj.isDeleted = true }
                for obj in realm.objects(RealmManualDialogueChapterAssignments.self) { obj.isDeleted = true }
                for obj in realm.objects(RealmManualDialoguePeopleCompletion.self) { obj.isDeleted = true }
                for obj in realm.objects(RealmIrodoriVoiceAsset.self) { obj.isDeleted = true }
                for obj in realm.objects(RealmSpeechSectionConfig.self) {
                    obj.isDeleted = true
                }
                for obj in realm.objects(RealmGlobalState.self) {
                    obj.isDeleted = true
                }
                for obj in realm.objects(RealmDisplaySetting.self) {
                    obj.isDeleted = true
                }
                for obj in realm.objects(RealmNovelTag.self) {
                    obj.isDeleted = true
                }
                for obj in realm.objects(RealmStoryBulk.self) {
                    obj.isDeleted = true
                }
            }
        }catch{
        }
    }

    fileprivate static func GetCloudRealmConfiguration() -> Realm.Configuration {
        return Realm.Configuration(
            fileURL: GetCloudRealmFilePath(),
            schemaVersion: currentSchemaVersion,
            migrationBlock: MigrateFunc,
            deleteRealmIfMigrationNeeded: deleteRealmIfMigrationNeeded,
            shouldCompactOnLaunch: { (totalBytes, usedBytes) in
                return totalBytes * 2 < usedBytes
        })
    }
    fileprivate static func GetCloudRealmWithoutLock(queue:DispatchQueue? = nil) throws -> Realm {
        let config = GetCloudRealmConfiguration()
        let realm = try Realm(configuration: config, queue: queue)
        realm.autorefresh = true
        return realm
    }
    static func GetCloudRealm(queue:DispatchQueue? = nil) throws -> Realm {
        lock.lock()
        defer {
            lock.unlock()
        }
        let realm = try GetCloudRealmWithoutLock(queue: queue)
        return realm
    }
    static func GetContainer() -> CKContainer {
        return CKContainer(identifier: CKContainerIdentifier)
    }
    fileprivate static func CreateSyncEngine() throws -> SyncEngine {
        let container = GetContainer()
        let realmConfiguration = RealmUtil.GetCloudRealmConfiguration()
        return SyncEngine(objects: [
            SyncObject(realmConfiguration: realmConfiguration, type: RealmCloudVersionChecker.self),
            StoryBulkDiagnosticSyncObject(configuration: realmConfiguration),
            SyncObject(realmConfiguration: realmConfiguration, type: RealmNovel.self),
            SyncObject(realmConfiguration: realmConfiguration, type: RealmSpeechModSetting.self),
            SyncObject(realmConfiguration: realmConfiguration, type: RealmSpeechWaitConfig.self),
            SpeakerDisplayNameSyncObject(configuration: realmConfiguration),
            SyncObject(realmConfiguration: realmConfiguration, type: RealmSpeechSectionConfig.self),
            ManualDialoguePersonSyncObject(configuration:realmConfiguration),
            SyncObject(realmConfiguration: realmConfiguration, type: RealmManualDialogueChapterAssignments.self),
            SyncObject(realmConfiguration: realmConfiguration, type: RealmManualDialoguePeopleCompletion.self),
            IrodoriVoiceSyncObject(configuration: realmConfiguration),
            SyncObject(realmConfiguration: realmConfiguration, type: RealmGlobalState.self),
            SyncObject(realmConfiguration: realmConfiguration, type: RealmDisplaySetting.self),
            SyncObject(realmConfiguration: realmConfiguration, type: RealmNovelTag.self),
            SyncObject(realmConfiguration: realmConfiguration, type: RealmBookmark.self),
            SyncObject(realmConfiguration: realmConfiguration, type: RealmNovelImportSetting.self),
            ], databaseScope: .private, container: container)
    }

    static func EnableSyncEngine() throws {
        lock.lock()
        defer { lock.unlock() }
        #if !os(watchOS)
        guard !cloudDataRemovalInProgress else { throw CloudDataRemovalError.busy }
        #endif
        if syncEngine != nil { return }
        self.syncEngine = try CreateSyncEngine()
    }
    
    static func stopSyncEngine() {
        syncEngine?.stopPrivatePulls()
        syncEngine = nil
    }
    #if !os(watchOS)
    // lockで同期エンジンの開始と排他する。回収の重複や削除中のZone再作成を防ぐ。
    private static var cloudDataRemovalInProgress = false
    private static var cloudDataRemoval: CloudDataRemoval?

    static func RemoveAllCloudSyncData(completion: @escaping (Result<Void, Error>) -> Void) {
        RunCloudMaintenance(removeData: true, completion: completion)
    }

    static func RecoverOutstandingCloudOperations(completion: @escaping (Result<Void, Error>) -> Void) {
        RunCloudMaintenance(removeData: false, completion: completion)
    }

    private static func RunCloudMaintenance(removeData: Bool, completion: @escaping (Result<Void, Error>) -> Void) {
        lock.lock()
        guard !cloudDataRemovalInProgress, !IsUseCloudRealm() else {
            let error: CloudDataRemovalError = cloudDataRemovalInProgress ? .busy : .syncEnabled
            lock.unlock()
            DispatchQueue.main.async { completion(.failure(error)) }
            return
        }
        cloudDataRemovalInProgress = true
        let retiringEngine = syncEngine
        syncEngine = nil
        let removal = CloudDataRemoval(client: CloudKitDataRemovalClient(container: GetContainer()),
                                       mode: removeData ? .removeData : .recoverOutstanding)
        cloudDataRemoval = removal
        lock.unlock()
        retiringEngine?.stopPrivatePulls()
        removal.start { result in
            // 一部だけ削除できた場合も、次回同期時に古いZoneやtokenを再利用しない。
            // 端末のRealmは削除しない。
            if removeData { ForceRemoveIceCreamDatabaseSyncTokens() }
            lock.lock()
            cloudDataRemoval = nil
            cloudDataRemovalInProgress = false
            lock.unlock()
            if case .success = result {
                ActivityIndicatorManager.disable(id: NovelSpeakerUtility.GetLongLivedOperationIDWatcherID())
            }
            switch result {
            case .success:
                AppInformationLogger.AddLog(message: removeData ? "iCloud同期データの削除と確認が完了しました" : "iCloudの保留処理の回収と確認が完了しました", isForDebug: true)
            case .failure(let error):
                let operation = removeData ? "iCloud同期データの削除" : "iCloudの保留処理の回収"
                AppInformationLogger.AddLog(message: "\(operation)を完了できませんでした: \(error)", isForDebug: true)
            }
            completion(result)
        }
    }
    #endif

    static func FetchAllLongLivedOperationIDs(completionHandler: @escaping ([CKOperation.ID]?, Error?) -> Void) {
        let container = GetContainer()
        container.fetchAllLongLivedOperationIDs(completionHandler: completionHandler)
    }
    static func GetCloudAccountStatus(completionHandler: @escaping (CKAccountStatus, Error?) -> Void) {
        let container = GetContainer()
        container.accountStatus(completionHandler: completionHandler)
    }
    @objc static func CheckCloudAccountStatus(completionHandler: @escaping (Bool, String?) -> Void) {
        if NiftyUtility.isTesting() {
            completionHandler(true, nil)
            return
        }
        GetCloudAccountStatus { (accountStatus, error) in
            if let error = error {
                completionHandler(false, error.localizedDescription)
                return
            }
            switch accountStatus {
            case .available:
                completionHandler(true, nil)
            case .restricted:
                completionHandler(false, NSLocalizedString("SettingsViewController_iCloudAccountInvalid_restricted", comment: "iCloud アカウントが制限付きの状態でしたので利用できません。"))
            case .noAccount:
                completionHandler(false, NSLocalizedString("SettingsViewController_iCloudAccountInvalid_noAccount", comment: "iCloud アカウントが設定されていません。"))
            case .temporarilyUnavailable:
                completionHandler(false, NSLocalizedString("SettingsViewController_iCloudAccountInvalid_temporarilyUnavailable", comment: "iCloud アカウントが利用できない状態のようです。(temporarilyUnavailable)"))
            case .couldNotDetermine:
                fallthrough
            @unknown default:
                completionHandler(false, NSLocalizedString("SettingsViewController_iCloudAccountInvalid_cloudNotDetermine", comment: "iCloud アカウントの状態を取得できませんでした。"))
            }
        }
    }
    // LongLivedOperationID が全部消えるまで待ちます。
    static func WaitAllLongLivedOperationIDCleared(watchInterval:TimeInterval = 1.0, completion:@escaping (()->Void)) {
        FetchAllLongLivedOperationIDs { (operationIDArray, error) in
            guard error == nil, let operationIDArray = operationIDArray, operationIDArray.count > 0 else {
                completion()
                return
            }
            DispatchQueue.global(qos: .background).asyncAfter(deadline: .now() + watchInterval) {
                WaitAllLongLivedOperationIDCleared(completion: completion)
            }
        }
    }
    
    static func CountAllCloudRealmRecords(realm:Realm) -> Int {
        let targetRealmClasses = [
            RealmCloudVersionChecker.self,
            RealmStoryBulk.self,
            RealmNovel.self,
            RealmSpeechWaitConfig.self,
            RealmSpeakerSetting.self,
            RealmSpeechSectionConfig.self,
            RealmManualDialoguePerson.self,
            RealmManualDialogueChapterAssignments.self,
            RealmIrodoriVoiceAsset.self,
            RealmGlobalState.self,
            RealmDisplaySetting.self,
            RealmNovelTag.self,
            RealmBookmark.self,
            RealmNovelImportSetting.self,
        ]
        var count = 0
        realm.refresh()
        for realmClass in targetRealmClasses {
            count += realm.objects(realmClass).count
        }
        return count
    }
    static func FetchCloudData(syncObjectType:AnyClass, predicate:NSPredicate) {
        // TODO: IceCream側でなんとかして欲しいんだけどどうしたもんか。
        //syncEngine?.query(syncObjectType: syncObjectType, predicate: predicate)
    }
    
    static var isCheckCloudDataIsValidInterrupt:Bool = false
    @objc static func SetCheckCloudDataIsValidInterrupt(isInterrupt:Bool) {
        isCheckCloudDataIsValidInterrupt = isInterrupt
    }
    enum CheckCloudDataIsValidResult {
        case validDataAlive
        case validDataNotAlive
        case dataAliveButNotValid
        case networkError
        case checkFailed
    }
    /// iCloud上にあるデータが使い物になるかどうかを確認します。
    /// 全てのデータが取得できたという事を確認する事が難しいため、
    /// 全てのデータが取得できていなかったとしても、使い物になるかどうかの確認だけをして、
    /// 使い物になりそうであれば completion method で true を返します。
    /// 動作としては、syncEngine?.pull() してから暫く待って、
    /// iCloud 側のデータが増えているならもう少し(timeoutLimitまで)待ってみて、
    /// それでも駄目なら駄目だったと返します(completion に false を入れて呼び出します)。
    /// timeout については、
    /// minimumTimeoutLimit の間、iCloud 上のデータのRecord数が 0 のまま新しい record を取得できないのであれば false
    /// record数は増えていたが、timeoutLimit の間に有効なデータが取得できなければ false を返す事になります。
    static func CheckCloudDataIsValid(minimumTimeoutLimit: TimeInterval = 10.0, timeoutLimit: TimeInterval = 60.0 * 5, completion: ((CheckCloudDataIsValidResult) -> Void)?) {

        // カンジ悪く必要そうなものを別途 fetch してしまいます(というか、RealmNovel や RealmStory は数が多すぎるので fetch したくないんですけど、syncEngine を起動した時に fetch が走ってしまいます)
        FetchCloudData(syncObjectType: RealmCloudVersionChecker.self, predicate: NSPredicate(format: "id = %@", RealmCloudVersionChecker.uniqueID))
        FetchCloudData(syncObjectType: RealmGlobalState.self, predicate: NSPredicate(format: "id = %@", RealmGlobalState.UniqueID))
        FetchCloudData(syncObjectType: RealmSpeakerSetting.self, predicate: NSPredicate(value: true))
        FetchCloudData(syncObjectType: RealmSpeechSectionConfig.self, predicate: NSPredicate(value: true))
        FetchCloudData(syncObjectType: RealmManualDialoguePerson.self, predicate: NSPredicate(value: true))
        FetchCloudData(syncObjectType: RealmManualDialogueChapterAssignments.self, predicate: NSPredicate(value: true))
        FetchCloudData(syncObjectType: RealmIrodoriVoiceAsset.self, predicate: NSPredicate(value: true))
        FetchCloudData(syncObjectType: RealmSpeechWaitConfig.self, predicate: NSPredicate(value: true))
        FetchCloudData(syncObjectType: RealmSpeechModSetting.self, predicate: NSPredicate(value: true))

        autoreleasepool {
            guard let realm = try? GetCloudRealm() else {
                completion?(.validDataNotAlive)
                return
            }
            realm.refresh()
            let startCount = CountAllCloudRealmRecords(realm: realm)
            let minimumTimelimitDate = Date(timeIntervalSinceNow: minimumTimeoutLimit)
            let timelimitDate = Date(timeIntervalSinceNow: timeoutLimit)
            if startCount > 0 && NovelSpeakerUtility.CheckDefaultSettingsAlive(realm: realm) {
                completion?(.validDataAlive)
                return
            }

            isCheckCloudDataIsValidInterrupt = false
            var syncEnginePullEnd:Bool = false
            syncEngine?.pull(completionHandler: { (err) in
                if let err = err {
                    print("syncEngine.pull completion error: \(err.localizedDescription)")
                }else{
                    print("syncEngine.pull completion. not error.")
                }
                syncEnginePullEnd = true
            })
            func watcher(completion: ((CheckCloudDataIsValidResult) -> Void)?, startCount:Int, minimumTimelimitDate:Date, timelimitDate:Date) {
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) {
                    if isCheckCloudDataIsValidInterrupt {
                        completion?(.checkFailed)
                        return
                    }
                    autoreleasepool {
                        guard let realm = try? GetCloudRealm() else {
                            completion?(.validDataNotAlive)
                            return
                        }
                        realm.refresh()
                        let currentCount = CountAllCloudRealmRecords(realm: realm)
                        if currentCount > startCount && NovelSpeakerUtility.CheckDefaultSettingsAlive(realm: realm) {
                            completion?(.validDataAlive)
                            FetchCloudData(syncObjectType: RealmStoryBulk.self, predicate: NSPredicate(value: true))
                            FetchCloudData(syncObjectType: RealmNovel.self, predicate: NSPredicate(value: true))
                            FetchCloudData(syncObjectType: RealmDisplaySetting.self, predicate: NSPredicate(value: true))
                            FetchCloudData(syncObjectType: RealmNovelTag.self, predicate: NSPredicate(value: true))
                            FetchCloudData(syncObjectType: RealmBookmark.self, predicate: NSPredicate(value: true))

                            return
                        }
                        if Date() > timelimitDate || syncEnginePullEnd == true {
                            if startCount < currentCount {
                                completion?(.dataAliveButNotValid)
                                return
                            }
                            completion?(.validDataNotAlive)
                            return
                        }
                        if startCount <= 0 && currentCount <= 0 && Date() > minimumTimelimitDate {
                            // minimumTimeoutLimit秒経っても count が 0 から何も増えてないということは多分何も入っていない
                            // ……と、思うんだけれど、ネットワークが繋がっていなくてもここに来てしまうので、
                            // 一応インターネットから何かを取り出せるかどうかを確認する。
                            NiftyUtility.httpGet(url: URL(string: NiftyUtility.IMPORTANT_INFORMATION_TEXT_URL)!, successAction: { (_, _) in
                                // 取り出せるのなら本当にデータは無いのだろうということで
                                // データは無かったと報告する
                                completion?(.validDataNotAlive)
                            }) { (err) in
                                // エラーしているならネットワークエラーっぽい
                                completion?(.networkError)
                            }
                            return
                        }
                        watcher(completion: completion, startCount: startCount, minimumTimelimitDate: minimumTimelimitDate, timelimitDate: timelimitDate)
                    }
                }
            }
            watcher(completion: completion, startCount: startCount, minimumTimelimitDate: minimumTimelimitDate, timelimitDate: timelimitDate)
        }
    }
    
    /// IceCream の使っている Custom Zone が作られたよフラグを管理している UserDefaults 値を消します。
    /// IceCream/IceCream/Classes/SyncObject.swift では
    /// UserDefaults.standard.set(newValue, forKey: T.className() + IceCreamKey.hasCustomZoneCreatedKey.value)
    /// とやっているようなので、それっぽいキーがあったら消す、という事をするわけです。
    static func ForceClearIceCreamCustomZoneCreatedFlug() {
        let defaults = UserDefaults.standard
        let targetIceCreamKeyArray = [ // wow! magic word!
            "icecream.keys.hasCustomZoneCreatedKey",
        ]
        for key in defaults.dictionaryRepresentation().keys {
            for targetKey in targetIceCreamKeyArray {
                if key.contains(targetKey) {
                    print("delete IceCream Key: \(key)")
                    defaults.removeObject(forKey: key)
                }
            }
        }
    }
    // IceCream の使っている iCloud 同期の状態管理をしている UserDefaults 値を消します。
    // (WARN: targetIceCreamKeyArray に書かれている値は IceCream の source code から推測して作られた値なので、
    // 将来的にこのままではおかしな動作になる可能性があります)
    // 効果としては、SyncEngine.pull() で取得される値が前回からの差分で更新があったもののみ、というのが「全て」に変わります。
    static func ForceRemoveIceCreamDatabaseSyncTokens() {
        let reset = {
            let defaults = UserDefaults.standard
            let targetIceCreamKeyArray = [ // wow! magic word!
                "icecream.keys.databaseChangesTokenKey",
                "icecream.keys.zoneChangesTokenKey",
                "icecream.keys.subscriptionIsLocallyCachedKey",
                "icecream.keys.hasCustomZoneCreatedKey",
            ]
            for key in defaults.dictionaryRepresentation().keys {
                for targetKey in targetIceCreamKeyArray {
                    if key.contains(targetKey) {
                        print("delete IceCream Key: \(key)")
                        defaults.removeObject(forKey: key)
                    }
                }
            }
        }
        if let engine = syncEngine { engine.resetPrivatePullCheckpoints(reset) }
        else { reset() }
    }
    @objc static func CloudPull() {
        syncEngine?.pull()
        #if !os(watchOS)
        if IsUseCloudRealm(){DispatchQueue.main.async{ManualDialogueCropSyncBridge.shared.request()}}
        #endif
    }
    @objc static func CloudPush() {
        syncEngine?.pushAll()
        #if !os(watchOS)
        if IsUseCloudRealm(){DispatchQueue.main.async{ManualDialogueCropSyncBridge.shared.request()}}
        #endif
    }
    
    // iCloud 上の全てのデータを消します
    static func ClearCloudData() throws {
        try EnableSyncEngine()
        ForceRemoveIceCreamDatabaseSyncTokens()
        CloudPull()
        WaitAllLongLivedOperationIDCleared {
            ClearCloudRealmModels()
            CloudPush()
        }
    }

    static let UseCloudRealmKey = "RealmUtil_UseCloudRealm"
    @objc static func IsUseCloudRealm() -> Bool {
        if IrodoriConfiguration.isRegistrationUITesting { return false }
        if NiftyUtility.isTesting() { return false }
        let defaults = UserDefaults.standard
        defaults.register(defaults: [UseCloudRealmKey: false])
        return defaults.bool(forKey: UseCloudRealmKey)
    }
    static func SetIsUseCloudRealm(isUse:Bool) {
        let defaults = UserDefaults.standard
        defaults.set(isUse, forKey: UseCloudRealmKey)
        NovelSpeakerNotificationTool.AnnounceRealmSettingChanged()
        #if !os(watchOS)
        if !NiftyUtility.isTesting(),!ManualDialogueUITestFixture.enabled{DispatchQueue.main.async{ManualDialogueCropSyncBridge.shared.settingChanged()}}
        #endif
    }
    // IsUseCloudRealm が true になるように書き換えます。
    // 同時に全ての NotificationToken を作り直させたり、
    // 使わなくなった Realm のデータファイルを消したりします。
    // 注: EnableSyncEngine() は呼び出しません。
    // というか、EnableSyncEngine() はこれを呼ぶ前の
    // iCloud側 が使えるかを確認する時に呼び出されているはずです。
    // これが呼び出されるのは iCloud側のデータ が正しく入っている
    // (つまり既に SyncEngine が動いている)状態のはずです。
    static func ChangeToCloudRealm()->CloudEnableResult {
        commitCloudEnable(preflight:cloudEnableBlock){
            SetIsUseCloudRealm(isUse:true)
            RealmObserverHandler.shared.AnnounceRestartObservers()
            RemoveLocalRealmFile()
        }
    }
    // IsUseCloudRealm が false になるように書き換えます。
    // 同時に全ての NotificationToken を作り直させたり、
    // 使わなくなった Realm のデータファイルを消したりします。
    static func ChangeToLocalRealm(){
        SetIsUseCloudRealm(isUse: false)
        stopSyncEngine()
        RealmObserverHandler.shared.AnnounceRestartObservers()
        RemoveCloudRealmFile()
    }
    #if DEBUG
    private final class TestRealmConfiguration: NSObject {
        let value: Realm.Configuration
        init(_ value: Realm.Configuration) { self.value = value }
    }
    static func withTemporaryRealmForTesting<T>(configuration: Realm.Configuration, operation: () throws -> T) rethrows -> T {
        precondition(NiftyUtility.isTesting())
        let key = "NovelSpeaker.TestRealmConfiguration"
        let dictionary = Thread.current.threadDictionary
        let previous = dictionary[key]
        dictionary[key] = TestRealmConfiguration(configuration)
        defer { if let previous { dictionary[key] = previous } else { dictionary.removeObject(forKey: key) } }
        return try operation()
    }
    #endif
    #if DEBUG && targetEnvironment(simulator)
    static var registrationUITestRealmConfiguration: Realm.Configuration?
    #endif
    static func GetRealm(queue:DispatchQueue? = nil) throws -> Realm {
        #if DEBUG && targetEnvironment(simulator)
        if IrodoriConfiguration.isRegistrationUITesting, let configuration = registrationUITestRealmConfiguration {
            return try Realm(configuration: configuration, queue: queue)
        }
        #endif
        #if DEBUG
        if NiftyUtility.isTesting(), let test = Thread.current.threadDictionary["NovelSpeaker.TestRealmConfiguration"] as? TestRealmConfiguration {
            return try Realm(configuration: test.value, queue: queue)
        }
        #endif
        if IsUseCloudRealm() {
            if syncEngine == nil {
                try EnableSyncEngine()
            }
            return try GetCloudRealm(queue: queue)
        }
        return try GetLocalRealm(queue: queue)
    }
    @discardableResult
    static func RealmBlock<Result>(block: (_ realm:Realm) throws -> Result) rethrows -> Result {
        return try autoreleasepool {
            let realm = try RealmUtil.GetRealm()
            return try block(realm)
        }
    }
    static func RealmDispatchQueueAsyncBlock(queue: DispatchQueue? = nil, block: @escaping (_ realm:Realm) -> Void) {
        (queue ?? DispatchQueue.main).async {
            autoreleasepool {
                guard let realm = try? RealmUtil.GetRealm(queue: queue) else {
                    return
                }
                block(realm)
            }
        }
    }
    
    @objc static func IsValidRealmData() -> Bool {
        return RealmBlock { (realm) -> Bool in
            return RealmGlobalState.GetInstanceWith(realm: realm) != nil
        }
    }
    static func refresh() {
        RealmBlock { (realm) in
            realm.refresh()
        }
    }

    // TODO: 書き込み失敗を無視している
    static func WriteWith(realm:Realm, withoutNotifying:[NotificationToken?] = [], block:((_ realm:Realm)->Void)) {
        //realm.refresh()
        guard realm.isInWriteTransaction == false else {
            block(realm)
            return
        }
        let withoutNotifying = withoutNotifying.filter { (token) -> Bool in
            token != nil
            } as! [NotificationToken]
        realm.beginWrite()
        block(realm)
        do {
            if withoutNotifying.count <= 0 {
                try realm.commitWrite()
            }else{
                try realm.commitWrite(withoutNotifying: withoutNotifying)
            }
        }catch{
            print("realm.write failed.")
        }
        writeCount += 1
        if writeCount % writeCountPullInterval == 0 && IsUseCloudRealm() {
            CloudPull()
        }
    }

    static func WriteWithReturn<Result>(realm:Realm, withoutNotifying:[NotificationToken?] = [], block:((_ realm:Realm)->Result)) -> Result {
        guard realm.isInWriteTransaction == false else {
            return block(realm)
        }
        let withoutNotifying = withoutNotifying.filter { (token) -> Bool in
            token != nil
            } as! [NotificationToken]
        realm.beginWrite()
        let result = block(realm)
        do {
            if withoutNotifying.count <= 0 {
                try realm.commitWrite()
            }else{
                try realm.commitWrite(withoutNotifying: withoutNotifying)
            }
        }catch{
            print("realm.write failed.")
        }
        writeCount += 1
        if writeCount % writeCountPullInterval == 0 && IsUseCloudRealm() {
            CloudPull()
        }
        return result
    }

    /// 保存に失敗したときにダウンロードを続行しないための書き込み。
    static func writeChecked(realm: Realm, block: () throws -> Void) throws {
        try realm.write(block)
        writeCount += 1
        if writeCount % writeCountPullInterval == 0 && IsUseCloudRealm() { CloudPull() }
    }

    static func Write(block:((_ realm:Realm)->Void)) {
        RealmBlock { (realm) in
            WriteWith(realm: realm, withoutNotifying: [], block: block)
        }
    }

    static func Write(withoutNotifying:[NotificationToken?], block:((_ realm:Realm)->Void)) {
        RealmBlock { (realm) in
            WriteWith(realm: realm, withoutNotifying: withoutNotifying, block: block)
        }
    }

    static func WriteReturn<Result>(block:((_ realm:Realm)->Result)) -> Result {
        return RealmBlock { (realm) in
            WriteWithReturn(realm: realm, withoutNotifying: [], block: block)
        }
    }

    static func WriteReturn<Result>(withoutNotifying:[NotificationToken?], block:((_ realm:Realm)->Result)) -> Result {
        return RealmBlock { (realm) in
            WriteWithReturn(realm: realm, withoutNotifying: withoutNotifying, block: block)
        }
    }

    static func Delete(realm:Realm, model:Object) {
        if var model = model as? CanWriteIsDeleted {
            model.isDeleted = true
        }
        if !IsUseCloudRealm() {
            realm.delete(model)
        }
    }
    static func LocalOnlyDelete(realm:Realm, model:Object) {
        if var model = model as? CanWriteIsDeleted {
            model.isDeleted = true
        }
        realm.delete(model)
    }
    
    @objc static func CheckIsLocalRealmCreated() -> Bool {
        let filePath = GetLocalRealmFilePath()
        if let path = filePath?.path {
            return FileManager.default.fileExists(atPath: path)
        }
        return false
    }
    @objc static func CheckIsCloudRealmCreated() -> Bool {
        let filePath = GetCloudRealmFilePath()
        if let path = filePath?.path {
            return FileManager.default.fileExists(atPath: path)
        }
        return false
    }

    static var runLoop:RunLoop? = nil
    static var runLoopThread:Thread? = nil
    @objc static func startRealmRunLoopThread() {
        runLoopThread = Thread {
            runLoop = RunLoop.current
            guard let thread = runLoopThread else { return }
            while thread.isCancelled != true {
                RunLoop.current.run(mode: .default, before: .distantFuture)
            }
            Thread.exit()
        }
        guard let thread = runLoopThread else { return }
        thread.name = "RealmUtil runLoopThread: \(UUID().uuidString)"
        thread.start()
    }
    static func doOnRunLoop(block: @escaping () -> Void) {
        guard let runLoop = runLoop else { return }
        autoreleasepool {
            runLoop.perform(block)
        }
    }
    static func stopRunLoop() {
        guard let thread = runLoopThread else { return }
        thread.cancel()
    }
    
    @objc static func sync() {
        self.RealmBlock { realm in
            realm.refresh()
        }
    }
    
}

extension Object {
    @discardableResult
    func RealmUtilBlock<Result>(block: (_ realm:Realm) throws -> Result) rethrows -> Result {
        if let realm = self.realm {
            return try block(realm)
        }
        return try RealmUtil.RealmBlock { (realm) -> Result in
            return try block(realm)
        }
    }
}

protocol CanWriteIsDeleted {
    var isDeleted: Bool { get set }
}

struct Story: Codable {
    var url:String = ""
    var subtitle:String = ""
    var content:String = ""
    var novelID:String = ""
    var chapterNumber = 0
    var downloadDate:Date = Date(timeIntervalSince1970: -1)
    
    enum CodingKeys: String, CodingKey {
        case url
        case subtitle
        case content
        case novelID
        case chapterNumber
        case downloadDate
    }
    init() {}
    init(url:String, subtitle:String, content:String, novelID:String, chapterNumber:Int, downloadDate:Date) {
        self.url = url
        self.subtitle = subtitle
        self.content = content
        self.novelID = novelID
        self.chapterNumber = chapterNumber
        self.downloadDate = downloadDate
    }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)

        url = try values.decode(String.self, forKey: CodingKeys.url)
        subtitle = try values.decode(String.self, forKey: CodingKeys.subtitle)
        content = NovelSpeakerUtility.NormalizeNewlineString(string:(try values.decode(String.self, forKey: CodingKeys.content)))
        novelID = try values.decode(String.self, forKey: CodingKeys.novelID)
        chapterNumber = try values.decode(Int.self, forKey: CodingKeys.chapterNumber)
        downloadDate = try values.decode(Date.self, forKey: CodingKeys.downloadDate)
    }
    
    func CreateDuplicateOne() -> Story {
        return Story(url: url, subtitle: subtitle, content: content, novelID: novelID, chapterNumber: chapterNumber, downloadDate: downloadDate)
    }
    
    func readLocation(realm: Realm) -> Int {
        guard let bookmark = RealmBookmark.SearchObjectFromWith(realm: realm, type: .novelSpeechLocation, hint: novelID), bookmark.chapterNumber == chapterNumber else { return 0 }
        return bookmark.location
    }
    
    var storyID:String {
        get {
            return RealmStoryBulk.CreateUniqueID(novelID: novelID, chapterNumber: chapterNumber)
        }
    }

    static func SetReadLocationWith(realm:Realm, novelID:String, chapterNumber:Int, location:Int) {
        let bookmark:RealmBookmark
        if let bookmarkTmp = RealmBookmark.SearchObjectFromWith(realm: realm, type: .novelSpeechLocation, hint: novelID) {
            bookmark = bookmarkTmp
        }else{
            bookmark = RealmBookmark()
            bookmark.novelID = novelID
            bookmark.id = RealmBookmark.CreateUniqueID(type: .novelSpeechLocation, hint: novelID)
        }
        bookmark.chapterNumber = chapterNumber
        bookmark.location = location
        realm.add(bookmark, update: .modified)
    }
    func SetCurrentReadLocationWith(realm:Realm, location:Int) {
        Story.SetReadLocationWith(realm: realm, novelID: novelID, chapterNumber: chapterNumber, location: location)
        if let novel = RealmNovel.SearchNovelWith(realm: realm, novelID: novelID) {
            novel.m_readingChapterReadingPoint = location
        }
    }
    func GetSubtitle() -> String {
        if subtitle.count > 0 {
            return subtitle
        }
        for line in content.components(separatedBy: .newlines) {
            let trimedLine = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimedLine.count > 0 {
                return trimedLine
            }
        }
        return "-"
    }
    
    func ownerNovel(realm: Realm) -> RealmNovel? {
        return RealmNovel.SearchNovelWith(realm: realm, novelID: novelID)
    }
}

// 現在実行中のバイナリの RealmUtil.currentSchemaVersion と、
// iCloud に保存されている currentSchemaVersion の違いを確認するための仕組みを提供します。
// 使い方としては RealmCloudVersionChecker.RunChecker() を呼び出して
// その RunChecker に与えた handler への呼び出しに適切に対応する、という形です。
// handler が呼び出された場合は iCloud に保存されているデータのバージョンが
// 現在実行中のバイナリでは対応できない未来のバージョンであるという事になるため、
// "一旦 SyncEngine を止めてから"
// 「iCloud の同期を止める」か
// 「アプリのアップデートを行う」の選択肢を出すような対応をユーザに求める
// といった対応を行うべきです。
// なお、この仕組みで発見できるのは「iCloud側に保存されている情報からすると
// 現在実行中のバイナリよりも新しいバージョンのデータ形式で
// iCloud側の情報が保存されている可能性がある」という事が検知できるだけです。
// なお、Realm+IceCream はそのようなデータ型でもそのまま使う事もできてしまうため、
// 古い schemaVersion のシステムが新しい schemaVersion のシステムのデータを書き換える事で
// データの不思議な改変が起こる可能性が発生します。
// 前述の通り、この仕組みは問題が発生している事を確認できるだけでその発生を止める事はできないため
// schemaVersion を上げる(データ型の変更を行う)場合には
// データの不思議な改変を起こさないような手法での更新を行う必要があることを肝に銘じてください。
// 問題が発生している事を確認できるだけ、というのは、
// iCloud側に保存されているデータが実行中の端末に降りてくるまでにタイムラグがあるため、
// この仕組みによって検知する「前」にデータを扱ってしまっている可能性があるためです。
// 従って、この仕組みではそのような問題へは対処"できません"。
//
// memo:
// 将来的にこの仕組みに頼る事になるような事がある場合に問題を大きくしないようにメモを残します。
// Realm+IceCream では class xxx : Object のメンバ変数を「追加」するだけにしたほうが良いです。
// メンバ変数の名前を変更した場合、iCloud上では
// 変更前のカラムが残った状態で変更後のカラムが追加されてしまいます。
// つまり、その後永遠に前のカラムが残った状態で運用されてしまうなどの問題が発生します。
// また、primaryKey に当たるメンバ変数の名前を変更する事は絶対に避けたほうが良いです。
// primaryKey が変わる前の object が残されてしまい、新しい primaryKey の object は観測できない、というような挙動を取ることになります。
// (なお、primaryKey を変更した後に最初に起動した端末ではその端末側に保存された Realm データが新しい primaryKey に変更されて保存されなおすために正常に動作したように見える挙動をとってしまうため、問題に気づきにくい状態になります)
// なお、似た話として Object の primaryKey を「書き換える」ような場合には
// 元の primaryKey の物を RealmUtil.delete() した上で、
// 新しく別の Object を生成して realm.write するべきです。
// そうしないと iCloud 上で古いデータが消えてしまいます。
@objc final class RealmCloudVersionChecker : Object {
    // インスタンスは一個限定です
    static let uniqueID = "NovelSepakerVersionChecker"
    @objc dynamic var id = RealmCloudVersionChecker.uniqueID
    @objc dynamic var isDeleted: Bool = false
    // 現在利用している RealmUtil.cloudCompatibleSchemaVersion を入れてある、という事にします
    @objc dynamic var currentSchemaVersion:Int = 0
    
    static func CheckCloudDataHasInvalidVersion() -> Bool {
        guard let cloudRealm = try? RealmUtil.GetCloudRealm(), let obj = cloudRealm.object(ofType: RealmCloudVersionChecker.self, forPrimaryKey: uniqueID) else { return false }
        return obj.currentSchemaVersion > RealmUtil.cloudCompatibleSchemaVersion
    }
    
    static var checkerObserverToken:NotificationToken? = nil
    // RunChecker() に渡した checkHandler が呼び出された時は
    // これに保存されている currentSchemaVersion が
    // このバイナリの期待している RealmUtil.cloudCompatibleSchemaVersion よりも大きい値だったという意味になります。
    static func RunChecker(checkerHandler:((_ newSchemaVersion:Int)->Void)?) {
        if !RealmUtil.IsUseCloudRealm() { return }
        RealmUtil.RealmBlock { (realm) -> Void in
            let obj:RealmCloudVersionChecker
            if let currentObj = realm.object(ofType: RealmCloudVersionChecker.self, forPrimaryKey: uniqueID) {
                obj = currentObj
            }else{
                obj = RealmCloudVersionChecker()
                obj.currentSchemaVersion = Int(RealmUtil.cloudCompatibleSchemaVersion)
                RealmUtil.WriteWith(realm: realm) { (realm) in
                    realm.add(obj, update: .modified)
                }
            }
            if obj.currentSchemaVersion > RealmUtil.cloudCompatibleSchemaVersion {
                checkerHandler?(obj.currentSchemaVersion)
                return
            }
            checkerObserverToken = obj.observe({ (change) in
                switch change {
                case .change(_, let propertys):
                    for property in propertys {
                        if property.name == "currentSchemaVersion", let newValue = property.newValue as? Int {
                            if newValue > RealmUtil.cloudCompatibleSchemaVersion {
                                checkerHandler?(newValue)
                            }else{
                                
                            }
                            break
                        }
                    }
                default:
                    break
                }
            })
            // このタイミングで現在のバイナリの currentSchemaVersion の方が
            // 保存されている currentSchemaVersion より新しければ、
            // その値で上書きしておきます。
            if obj.currentSchemaVersion < RealmUtil.cloudCompatibleSchemaVersion {
                RealmUtil.WriteWith(realm: realm, withoutNotifying: [checkerObserverToken]) { (realm) in
                    obj.currentSchemaVersion = Int(RealmUtil.cloudCompatibleSchemaVersion)
                }
            }
        }
    }
    static func StopChecker() {
        checkerObserverToken = nil
    }
    
    override class func primaryKey() -> String? {
        return "id"
    }
    
    override static func indexedProperties() -> [String] {
        return ["id", "isDeleted"]
    }
}
extension RealmCloudVersionChecker: CKRecordConvertible {
}
extension RealmCloudVersionChecker: CKRecordRecoverable {
}
extension RealmCloudVersionChecker: CanWriteIsDeleted {
}

// MARK: Model
@objc final class RealmStoryBulk : Object {
    @objc dynamic var id = "" // primary key は RealmStoryBulk.CreateUniqueID() で生成したものを使います。
    @objc dynamic var isDeleted: Bool = false
    @objc dynamic var novelID = ""
    @objc dynamic var chapterNumber = 0
    //let contentArray = List<Data>()
    @objc dynamic var storyListAsset:CreamAsset?
    
    static var bulkCount = 100
    static var storyCache:Story? = nil
    static var isLoadStoryArrayCacheEnabled = false
    static var bulkStoryArrayCacheID:String? = nil
    static var bulkStoryArrayCache:[Story]? = nil
    
    // URL をファイル名として使いやすい文字列に変換します。具体的には、
    // 1. "/" を "%2F" に変換する(a)
    // 2. 変換後の文字列の長さが250未満であればそれを使う (FILE_MAX が 255 らしいので)
    // 3. Deflate で圧縮してbase64表現にしてみる(b)
    //    (b) が (a) よりも短い文字列であれば (b) を使う。そうでなければ (a) を使う。
    // というような事をします。
    // PATH_MAX は 1024 らしいのだけれど、保存場所のpathがどのくらいの深さにあるのかわからんのでなんとも言えない。
    static func URIToUniqueID(urlString:String) -> String {
        let tmpString = urlString.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: "/").inverted) ?? urlString
        if tmpString.count < 250 {
            return tmpString
        }
        guard let data = urlString.data(using: .utf8), let zipedData = NiftyUtility.compress(data: data) else {
            return tmpString
        }
        let base64ZipedData = zipedData.base64EncodedString()
        if base64ZipedData.count < tmpString.count {
            return base64ZipedData
        }
        return tmpString
    }
    // deflate の後 base64 にされたものか、"/" を "%2F" に変換されたもののどちらかが入っているはずなので
    // とりあえず base64 decode できるかを試して失敗したら "%2F" を元に戻したものを返します。
    static func UniqueIDToURI(uniqueID:String) -> String {
        guard let zipedData = Data(base64Encoded: uniqueID), let data = NiftyUtility.decompress(data: zipedData), let uri = String(data: data, encoding: .utf8) else {
            return uniqueID.replacingOccurrences(of: "%2f", with: "/").replacingOccurrences(of: "%2F", with: "/")
        }
        return uri
    }
    static func CreateUniqueID(novelID:String, chapterNumber:Int) -> String {
        return "\(chapterNumber):\(URIToUniqueID(urlString: novelID))"
    }
    static func CalcBulkChapterNumber(chapterNumber:Int) -> Int {
        return Int((chapterNumber - 1) / bulkCount) * bulkCount
    }
    static func CreateUniqueBulkID(novelID:String, chapterNumber:Int) -> String {
        let chapterNumberBulk = CalcBulkChapterNumber(chapterNumber: chapterNumber)
        return CreateUniqueID(novelID: novelID, chapterNumber: chapterNumberBulk)
    }
    static func StoryIDToNovelID(storyID:String) -> String {
        if let colonIndex = storyID.firstIndex(of: ":") {
            let index = storyID.index(colonIndex, offsetBy: 1)
            return UniqueIDToURI(uniqueID: String(storyID[index...]))
        }
        return ""
    }
    static func StoryIDToChapterNumber(storyID:String) -> Int {
        if let index = storyID.firstIndex(of: ":") {
            let numString = String(storyID[..<index])
            if let result = Int(numString) {
                return result
            }
        }
        return 0
    }
    static func StoryIDToBulkID(storyID:String) -> String {
        return CreateUniqueBulkID(novelID: StoryIDToNovelID(storyID: storyID), chapterNumber: StoryIDToChapterNumber(storyID: storyID))
    }
    
    static func StoryZipedAssetToStoryArray(zipedData:Data, onFailure: ((String) -> Void)? = nil) -> [Story]? {
        guard let data = NiftyUtility.decompress(data: zipedData) else {
            onFailure?("decompressionFailed")
            MemoryTraceLogger.Add("StoryZipedAssetToStoryArray decompress_failed zipBytes=\(zipedData.count)")
            print("LoadStoryArray dataInflate() failed.")
            return nil
        }
        MemoryTraceLogger.Add("StoryZipedAssetToStoryArray decode_begin zipBytes=\(zipedData.count) rawBytes=\(data.count)")
        guard let storyDict = try? JSONDecoder().decode([Story].self, from: data) else {
            onFailure?("decodeFailed")
            MemoryTraceLogger.Add("StoryZipedAssetToStoryArray decode_failed zipBytes=\(zipedData.count) rawBytes=\(data.count)")
            print("LoadStoryArray JSONDecoder.decode failed.")
            return nil
        }
        MemoryTraceLogger.Add("StoryZipedAssetToStoryArray decode_end rawBytes=\(data.count) storyCount=\(storyDict.count)")
        return storyDict
    }
    
    static func StoryCreamAssetToStoryArray(asset:CreamAsset, onFailure: ((String) -> Void)? = nil) -> [Story]? {
        guard let zipedData = asset.storedData() else {
            onFailure?("fileReadFailed")
            MemoryTraceLogger.Add("StoryCreamAssetToStoryArray storedData_nil file=\(asset.filePath.lastPathComponent)")
            print("LoadStoryArray storedData() return nil. filePath: \(asset.filePath.absoluteString)")
            return nil
        }
        return StoryZipedAssetToStoryArray(zipedData: zipedData, onFailure: onFailure)
    }
    
    func LoadStoryArray(onFailure: ((String) -> Void)? = nil) -> [Story]? {
        if RealmStoryBulk.isLoadStoryArrayCacheEnabled,
           let cachedBulkID = RealmStoryBulk.bulkStoryArrayCacheID,
           cachedBulkID == self.id,
           let cachedStoryArray = RealmStoryBulk.bulkStoryArrayCache {
            MemoryTraceLogger.Add("LoadStoryArray cache_hit bulkID=\(self.id) novelID=\(self.novelID) bulkChapter=\(self.chapterNumber) storyCount=\(cachedStoryArray.count)")
            return cachedStoryArray
        }
        guard let asset = self.storyListAsset else {
            onFailure?("assetMissing")
            MemoryTraceLogger.Add("LoadStoryArray asset_nil bulkID=\(self.id) novelID=\(self.novelID) bulkChapter=\(self.chapterNumber)")
            print("LoadStoryArray storyListAsset is nil")
            return nil
        }
        MemoryTraceLogger.Add("LoadStoryArray begin bulkID=\(self.id) novelID=\(self.novelID) bulkChapter=\(self.chapterNumber)")
        guard let storyArray = RealmStoryBulk.StoryCreamAssetToStoryArray(asset: asset, onFailure: onFailure) else {
            MemoryTraceLogger.Add("LoadStoryArray decode_failed bulkID=\(self.id) novelID=\(self.novelID) bulkChapter=\(self.chapterNumber)")
            return nil
        }
        if RealmStoryBulk.isLoadStoryArrayCacheEnabled {
            RealmStoryBulk.bulkStoryArrayCacheID = self.id
            RealmStoryBulk.bulkStoryArrayCache = storyArray
        }
        MemoryTraceLogger.Add("LoadStoryArray end bulkID=\(self.id) novelID=\(self.novelID) bulkChapter=\(self.chapterNumber) storyCount=\(storyArray.count)")
        return storyArray
    }
    func LoadCreamAssetBinary() -> Data? {
        guard let asset = self.storyListAsset else {
            print("LoadStoryArray storyListAsset is nil")
            return nil
        }
        return asset.storedData()
    }

    private var shouldProtectSyncAssetWrite: Bool {
        if let file = realm?.configuration.fileURL {
            return file == RealmUtil.GetCloudRealmFilePath()
        }
        return RealmUtil.IsUseCloudRealm()
    }

    func OverrideCreamAssetBinary(data: Data) {
        self.storyListAsset = CreamAsset.create(object: self, propName: "", data: data,
                                            protectPendingUpload: shouldProtectSyncAssetWrite)
    }
    @discardableResult
    func OverrideStoryListAsset(storyArray:[Story], onSavedBytes: ((Data) -> Void)? = nil) -> Bool {
        guard let data = try? JSONEncoder().encode(storyArray),
              let zipedData = NiftyUtility.compress(data: data),
              let asset = CreamAsset.create(object: self, propName: "", data: zipedData,
                                            protectPendingUpload: shouldProtectSyncAssetWrite) else {
            print("WARN: [Story] の本文ファイルの保存に失敗した")
            return false
        }
        self.storyListAsset = asset
        onSavedBytes?(zipedData)
        return true
    }

    enum DownloadWriteError: Error {
        case unreadableBulk(firstChapter: Int)
        case missingPredecessor(Int)
        case assetWriteFailed(firstChapter: Int)
        case novelMissing
    }

    struct DownloadAssetWrite {
        let first: Int
        let savedBytes: Data
        let chapters: [Int]

        /// Observe the actual file after Realm committed. Identical bytes already
        /// prove which chapters are present, without decompressing the bulk twice.
        func readBack(realm: Realm, novelID: String) -> NovelDownloadDiagnosticEvent {
            let limit = NovelDownloadDiagnosticTrace.maxSampleBytes
            var numbers = ["first": first, "expectedCount": chapters.count, "expectedCompressedBytes": savedBytes.count]
            guard savedBytes.count <= limit else {
                return .init("postCommitReadBack", numbers, status: "sizeLimit")
            }
            guard let bulk = RealmStoryBulk.SearchStoryBulkWith(realm: realm, novelID: novelID, chapterNumber: first) else {
                return .init("postCommitReadBack", numbers, status: "noRecord")
            }
            guard let asset = bulk.storyListAsset else {
                return .init("postCommitReadBack", numbers, status: "assetMissing")
            }
            do {
                let file = try FileHandle(forReadingFrom: asset.filePath)
                defer { try? file.close() }
                let fileLength = try file.seekToEnd()
                guard fileLength <= UInt64(limit) else {
                    numbers["observedBytesAtLeast"] = Int(clamping: fileLength)
                    return .init("postCommitReadBack", numbers, status: "sizeLimit")
                }
                try file.seek(toOffset: 0)
                var current = Data()
                while current.count <= limit,
                      let chunk = try file.read(upToCount: limit + 1 - current.count), !chunk.isEmpty {
                    current.append(chunk)
                }
                guard current.count <= limit else {
                    numbers["observedBytesAtLeast"] = current.count
                    return .init("postCommitReadBack", numbers, status: "sizeLimit")
                }
                numbers["compressedBytes"] = current.count
                numbers["assetRevision"] = NovelDownloadDiagnosticTrace.assetRevision(current)
                if current == savedBytes {
                    return .init("postCommitReadBack", numbers, chapters: Array(chapters.prefix(100)), status: "matchesWrite")
                }
                numbers["expectedAssetRevision"] = NovelDownloadDiagnosticTrace.assetRevision(savedBytes)
                var failure: String?
                guard let entries = RealmStoryBulk.StoryZipedAssetToStoryArray(zipedData: current, onFailure: { failure = $0 }) else {
                    return .init("postCommitReadBack", numbers, status: failure ?? "decodeFailed")
                }
                let observed = entries.map(\.chapterNumber).sorted()
                numbers["observedCount"] = observed.count
                return .init("postCommitReadBack", numbers, chapters: Array(observed.prefix(100)), status: "bytesChanged")
            } catch {
                numbers["cocoaCode"] = (error as NSError).code
                return .init("postCommitReadBack", numbers, status: "fileReadFailed")
            }
        }
    }

    /// 既存の欠番は埋められるが、新しい欠番は作らない。全件を検証してから本文に触る。
    static func appendDownloadedStories(realm: Realm, novelID: String, stories: [Story],
                                        observe: ((NovelDownloadDiagnosticEvent) -> Void)? = nil,
                                        noteWrite: ((DownloadAssetWrite) -> Void)? = nil) throws -> [Story] {
        let groups = Dictionary(grouping: stories) { CalcBulkChapterNumber(chapterNumber: $0.chapterNumber) }
        var boundaryReads = Set<Int>()
        if observe != nil {
            for story in stories where NovelDownloadDiagnosticTrace.isBoundaryChapter(story.chapterNumber) {
                boundaryReads.insert(CalcBulkChapterNumber(chapterNumber: story.chapterNumber))
                if story.chapterNumber > 1 {
                    boundaryReads.insert(CalcBulkChapterNumber(chapterNumber: story.chapterNumber - 1))
                }
            }
        }
        var loaded: [Int: [Int: Story]] = [:]
        func contents(base: Int) throws -> [Int: Story] {
            if let cached = loaded[base] { return cached }
            var result: [Int: Story] = [:]
            if let bulk = SearchStoryBulkWith(realm: realm, novelID: novelID, chapterNumber: base + 1) {
                // Inspect the actual asset, not the playback cache. Never attach paths/errors' strings.
                var properties = ["first": base + 1]
                guard let asset = bulk.storyListAsset else {
                    observe?(.init("bulkReadFailed", properties, status: "assetMissing"))
                    throw DownloadWriteError.unreadableBulk(firstChapter: base + 1)
                }
                let bytes: Data
                do { bytes = try Data(contentsOf: asset.filePath) }
                catch {
                    if observe != nil {
                        properties["cocoaCode"] = (error as NSError).code
                        properties["fileExistsAfterRead"] = FileManager.default.fileExists(atPath: asset.filePath.path) ? 1 : 0
                        if let underlying = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError,
                           underlying.domain == NSPOSIXErrorDomain {
                            properties["posixCode"] = underlying.code
                        }
                        observe?(.init("bulkReadFailed", properties, status: "fileReadFailed"))
                    }
                    throw DownloadWriteError.unreadableBulk(firstChapter: base + 1)
                }
                properties["compressedBytes"] = bytes.count
                var decodeFailure: String?
                guard let entries = StoryZipedAssetToStoryArray(zipedData: bytes, onFailure: { decodeFailure = $0 }) else {
                    observe?(.init("bulkReadFailed", properties, status: decodeFailure))
                    throw DownloadWriteError.unreadableBulk(firstChapter: base + 1)
                }
                for entry in entries { result[entry.chapterNumber] = entry }
                if observe != nil {
                    let chapters = result.keys.sorted()
                    if boundaryReads.contains(base), bytes.count <= NovelDownloadDiagnosticTrace.maxSampleBytes {
                        // Reuse the bytes required for the append. Avoid hashing
                        // full bulks on every ordinary page.
                        properties["assetRevision"] = NovelDownloadDiagnosticTrace.assetRevision(bytes)
                    }
                    properties["count"] = chapters.count
                    properties["decodedCount"] = entries.count
                    properties["firstPresent"] = chapters.first
                    properties["lastPresent"] = chapters.last
                    // mtime and inode correlate file replacement without exporting any paths or content.
                    if let attrs = try? FileManager.default.attributesOfItem(atPath: asset.filePath.path) {
                        properties["mtimeEpochMsAfterRead"] = (attrs[.modificationDate] as? Date).map { Int($0.timeIntervalSince1970 * 1000) }
                        properties["inodeAfterRead"] = (attrs[.systemFileNumber] as? NSNumber)?.intValue
                    }
                    observe?(.init("bulkRead", properties, chapters: Array(chapters.prefix(100)), status: "readable"))
                }
            } else if observe != nil {
                let existsAsDeleted = realm.object(ofType: RealmStoryBulk.self,
                    forPrimaryKey: CreateUniqueID(novelID: novelID, chapterNumber: base))?.isDeleted == true
                observe?(.init("bulkRead", ["first": base + 1], status: existsAsDeleted ? "markedDeleted" : "noRecord"))
            }
            loaded[base] = result
            return result
        }
        var writes: [(Int, [Int: Story])] = []
        var added: [Story] = []
        var stagedChapters: Set<Int> = []
        for base in groups.keys.sorted() {
            guard let group = groups[base] else { continue }
            var entries = try contents(base: base)
            let startCount = entries.count
            for story in group.sorted(by: { $0.chapterNumber < $1.chapterNumber }) {
                let number = story.chapterNumber
                if entries[number] != nil { continue }
                if number > 1 {
                    let previous = number - 1
                    let previousBase = CalcBulkChapterNumber(chapterNumber: previous)
                    let previousEntries = try previousBase == base ? entries : contents(base: previousBase)
                    let present = previousEntries[previous] != nil
                    observe?(.init("predecessorCheck", ["chapter": previous, "attempted": number, "first": previousBase + 1],
                                   status: !present ? "missing" : stagedChapters.contains(previous) ? "stagedInThisWrite" : "readFromAsset"))
                    guard present else {
                        observe?(.init("missingPredecessor", ["chapter": previous, "attempted": number,
                            "previousBulkFirst": previousBase + 1, "targetBulkFirst": base + 1,
                            "previousPresentCount": previousEntries.count],
                            chapters: Array(previousEntries.keys.sorted().prefix(100))))
                        throw DownloadWriteError.missingPredecessor(previous)
                    }
                }
                entries[number] = story
                if observe != nil { stagedChapters.insert(number) }
                added.append(story)
            }
            loaded[base] = entries
            if entries.count > startCount { writes.append((base, entries)) }
        }
        for (base, entries) in writes {
            let bulk = SearchStoryBulkWith(realm: realm, novelID: novelID, chapterNumber: base + 1) ?? RealmStoryBulk()
            if bulk.realm == nil {
                bulk.id = CreateUniqueID(novelID: novelID, chapterNumber: base)
                bulk.novelID = novelID
                bulk.chapterNumber = base
            }
            let ordered = entries.values.sorted { $0.chapterNumber < $1.chapterNumber }
            guard bulk.OverrideStoryListAsset(storyArray: ordered, onSavedBytes: { bytes in
                noteWrite?(.init(first: base + 1, savedBytes: bytes, chapters: ordered.map(\.chapterNumber)))
            }) else {
                observe?(.init("assetWriteFailed", ["first": base + 1, "count": entries.count]))
                throw DownloadWriteError.assetWriteFailed(firstChapter: base + 1)
            }
            bulkStoryArrayCacheID = nil
            bulkStoryArrayCache = nil
            storyCache = nil
            realm.add(bulk, update: .modified)
        }
        return added
    }
    #if false
    // 複数同時に登録する奴がチェックをサボっているために壊れたデータを生成してしまう可能性があるのでそれをチェックしながら追加するようなものを作ろうと思ったけれど、うまく作れていない物の残骸
    //
    /// Story を複数同時に登録する場合に使います。
    /// 注意: storyArray は chapterNumber が小さい順に sort されており、かつ、chapterNumber に抜けが無い事が必要です。
    /// SetStoryArrayWith() 内部ではその事実を"確認しません"。
    static func SetStoryArrayWith_new(realm:Realm, storyArray:[Story]) {
        print("SetStoryArrayWith in: \(storyArray.count)")
        func mergeBulkStoryArray(originalBulkStoryArray:[Story]?, newStoryArray:[Story]) -> [Story] {
            guard let newFirstStory = newStoryArray.first else {
                AppInformationLogger.AddLog(message: "newStoryArray に中身がありませんでしたので、空の配列を返します。", isForDebug: true)
                return []
            }
            let novelID = newFirstStory.novelID
            let bulkChapterNumber = CalcBulkChapterNumber(chapterNumber: newFirstStory.chapterNumber)
            if let originalFirstStory = originalBulkStoryArray?.first, originalFirstStory.chapterNumber != bulkChapterNumber {
                AppInformationLogger.AddLog(message: "originalBulkStoryArray が存在するのにその bulk の最初の chapterNumber(\(bulkChapterNumber)) の chapter が最初の chapter になっていない (\(originalFirstStory.chapterNumber) だった) ので、空の配列を返します。", isForDebug: true)
                return []
            }
            // lastChapterNumber: この bulk に保存されるべき chapter の最後の物
            // これは、newStoryArray の最後の物か、originalBulkStoryArray の最後の物のどちらか大きい値の物になるべき。
            var lastChapterNumber:Int = bulkChapterNumber
            lastChapterNumber = max(lastChapterNumber, originalBulkStoryArray?.last?.chapterNumber ?? 0)
            lastChapterNumber = max(lastChapterNumber, newStoryArray.last?.chapterNumber ?? 0)
            var currentChapterNumber = bulkChapterNumber
            var originalIndex:Int = 0
            var newIndex:Int = 0
            var result:[Story] = []
            var dummyDataAlertLogged = false
            // 一つづつ走査してresultに入れる。入れる優先順位は newStoryArray > originalBulkStoryArray > dummy の順
            while currentChapterNumber < lastChapterNumber {
                if newStoryArray.count > newIndex, currentChapterNumber == newStoryArray[newIndex].chapterNumber {
                    result.append(newStoryArray[newIndex])
                    newIndex += 1
                    originalIndex += 1
                    currentChapterNumber += 1
                    dummyDataAlertLogged = false
                    continue
                }else if let originalArray = originalBulkStoryArray, originalArray.count > originalIndex, currentChapterNumber == originalArray[originalIndex].chapterNumber {
                    result.append(originalArray[originalIndex])
                    originalIndex += 1
                    currentChapterNumber += 1
                    dummyDataAlertLogged = false
                    continue
                }
                // ここに来るということは、追加するべき物が newStoryArray にも originalBulkStoryArray にもなかった。ということでダミーデータで埋める
                if dummyDataAlertLogged == false {
                    AppInformationLogger.AddLog(message: "newStoryArray にも originalBulkStoryArray にも無い chapterNumber(\(currentChapterNumber)) を追加しないといけなかったので、ダミーデータを追加します。", isForDebug: true)
                    dummyDataAlertLogged = true
                }
                var dummyStory = Story()
                dummyStory.content = "-"
                dummyStory.chapterNumber = currentChapterNumber
                dummyStory.novelID = novelID
                result.append(dummyStory)
                currentChapterNumber += 1
            }
            return result
        }
        // [Story] を bulkCount に整列された [[Story]] に変換します
        func splitStoryArray(storyArray:[Story]) -> [[Story]] {
            var result:[[Story]] = []
            var index = 0
            while index < storyArray.count {
                let current = storyArray[index]
                let bulkChapterNumber = CalcBulkChapterNumber(chapterNumber: current.chapterNumber)
                let sliceMaxIndex = min(bulkCount - (current.chapterNumber - bulkChapterNumber), storyArray.count - index)
                let slice = storyArray[index..<sliceMaxIndex]
                result.append(Array(slice))
                index += sliceMaxIndex
            }
            return result
        }
        guard let firstChapter = storyArray.first, let lastChapter = storyArray.last else { return }
        let firstChapterNumber = firstChapter.chapterNumber
        let lastChapterNumber = lastChapter.chapterNumber
        for (i, s) in storyArray.enumerated() {
            if s.chapterNumber != (i + firstChapterNumber) {
                AppInformationLogger.AddLog(message: "追加されようとしている [Story] は chapterNumber にずれがあるようです。エラーとして追加はせず終了します。\n期待している chapterNumber: \(i + firstChapterNumber), 実際の chapterNumber: \(s.chapterNumber)", isForDebug: true)
                return
            }
        }
        let firstBulkChapterNumber = CalcBulkChapterNumber(chapterNumber: firstChapterNumber)
        var bulkIndex = 1
        while bulkIndex < firstBulkChapterNumber {
            
        }
        let splitedNewStoryArray = splitStoryArray(storyArray: storyArray)
        for bulkStoryArray in splitedNewStoryArray {
            guard let first = bulkStoryArray.first else { continue }
            
        }
        // 入力された [Story] よりも前の bulk が存在しなかった場合、それについてはダミーデータを入れておく必要があります。
        if let firstStory = storyArray.first {
            var bulkChapterNumber = CalcBulkChapterNumber(chapterNumber: firstStory.chapterNumber)
            while bulkChapterNumber > 0 {
                
            }
        }
        
        while storyArray.count > index {
            // 入力された [Story] を bulkCount 毎に処理します。
            // 既存の bulk があった場合には、その bulk の中に入っている [Story] を上書きする形で処理します。
            // また、bulk 内の [Story] が足りない場合にはダミーの [Story] を追加します。
            let currentStory = storyArray[index]
            let currentChapterNumber = currentStory.chapterNumber
            // 今入れようとしているBulkの [Story] を格納する配列
            var bulkStoryArray:[Story] = []
            let bulkOptional = SearchStoryBulkWith(realm: realm, novelID: currentStory.novelID, chapterNumber: currentChapterNumber)
            let prevBulkStoryArrayOptional = bulkOptional?.LoadStoryArray()
            if let bulk = bulkOptional, bulk.chapterNumber != currentChapterNumber, var prevBulkStoryArray = prevBulkStoryArrayOptional {
                // bulkの開始点である chapterNumber(bulkChapterNumber) と、入力された [Story] の(現時点での)先頭の chapterNumber が違うということで、既に保存されている bulk の中の [Story] が必要となる。
                if bulk.chapterNumber > currentChapterNumber {
                    AppInformationLogger.AddLog(message: "FATAL: [Story] を追加しようとした時、bulkの先頭の chapterNumber(\(bulk.chapterNumber))の方が追加されようとしている側の chapterNumber(\(currentChapterNumber)) よりも大きくなっています。これはロジック的に起こり得ないはずです。", appendix: [:], isForDebug: true)
                    return
                }
                // bulkChapterNumber != currentChapterNumber で、かつ、bulkChapterNumber > currentChapterNumber なのであるから、bulkChapterNumber < currentChapterNumber である。
                // 従って、内部に保存されている bulk の側から Story を取り出して埋めてやる必要がある。
                // lessChapterCount: 内部に保存されている bulk の側から埋められるべき Story の数
                let lessChapterCount = currentChapterNumber - bulk.chapterNumber
                if prevBulkStoryArray.count < lessChapterCount {
                    AppInformationLogger.AddLog(message: "[Story] を追加されようとしたけれど、追加されようとしている Story は Bulk内に保存されている Story よりも未来の物で、その間が存在しないようです。仕方がないので空の Story を追加します。", appendix: [
                        "既存のBulkの chapterNumber (開始点)": "\(bulk.chapterNumber)",
                        "既存のBulkの LoadStoryArray().count": "\(prevBulkStoryArray.count)",
                        "既存のBulkの .last.chapterNumber": "\(prevBulkStoryArray.last?.chapterNumber ?? -1)",
                        "追加されようとしている [Story].first.chapterNumber": "\(currentStory.chapterNumber)",
                    ], isForDebug: true)
                    var dummyStory = Story()
                    dummyStory.novelID = currentStory.novelID
                    dummyStory.chapterNumber = bulk.chapterNumber + prevBulkStoryArray.count
                    dummyStory.content = NSLocalizedString("RealmStoryBulk_DummStoryContent", comment: "-")
                    while prevBulkStoryArray.count < lessChapterCount {
                        prevBulkStoryArray.append(dummyStory)
                    }
                }
                bulkStoryArray.append(contentsOf: prevBulkStoryArray)
            }
            // この if文 を抜けてきた時点で、bulkStoryArray には入力された [Story] では足りない分の [Story] が格納されている
            // capacity: bulkCount まで詰めるとあと何個の Story が入れられるか
            let capacity = bulkCount - bulkStoryArray.count
            // storyArray から今回bulkに入れる Story の数
            let insertCount = min(capacity, storyArray.count - index)
            let sliceStoryArray = storyArray[index..<insertCount + index]
            bulkStoryArray.append(contentsOf: sliceStoryArray)
            // この時点で bulkStoryArray.count は bulkCount を上回っていないはずです
            assert(bulkStoryArray.count <= bulkCount)

            if let prevBulkStoryArray = prevBulkStoryArrayOptional, bulkStoryArray.count < prevBulkStoryArray.count {
                // 先に bulk に入っていた Story で追加された Story よりも後ろの物があった
                let sliceStoryArray = prevBulkStoryArray[bulkStoryArray.count..<prevBulkStoryArray.count]
                bulkStoryArray.append(contentsOf: sliceStoryArray)
            }
            // この時点でも bulkStoryArray.count は bulkCount を上回っていないはずです
            assert(bulkStoryArray.count <= bulkCount)

            let bulk:RealmStoryBulk
            if let originalBulk = bulkOptional {
                bulk = originalBulk
                if let cachedBulkID = bulkStoryArrayCacheID, cachedBulkID == bulk.id {
                    bulkStoryArrayCacheID = nil
                    bulkStoryArrayCache = nil
                }
            }else{
                bulk = RealmStoryBulk()
                bulk.id = CreateUniqueBulkID(novelID: currentStory.novelID, chapterNumber: currentStory.chapterNumber)
                bulk.novelID = currentStory.novelID
                bulk.chapterNumber = StoryIDToChapterNumber(storyID: bulk.id)
            }
            print("SetStoryArrayWith bulkChapter: \(bulk.chapterNumber) assign [Story].count: \(bulkStoryArray.count)")
            bulk.OverrideStoryListAsset(storyArray: Array(bulkStoryArray))
            realm.add(bulk, update: .modified)
            index += bulkStoryArray.count
        }
    }
    #endif
    
    // 一つのBulkに属するStoryの配列を一度に追加します。
    // 以前に登録されているものが残る形で保存されます。
    // 追加されたStoryのうち最後のもののChapterNumberを返します
    // bulk の中にchapterの抜けがあっても気にせず単にsortしたものを入れます。
    private static func SetStoryArrayOneBulkWith(realm:Realm, novelID: String, chapterNumber:Int, storyArray:[Story]) -> Story? {
        // とりあえず古いものがあるなら取り出す
        let targetBulk:RealmStoryBulk
        let oldStoryArray:[Story]
        if let oldBulk = SearchStoryBulkWith(realm: realm, novelID: novelID, chapterNumber: chapterNumber), let bulkStoryArray = oldBulk.LoadStoryArray() {
            oldStoryArray = bulkStoryArray
            targetBulk = oldBulk
        }else{
            // 古いものが無いなら空のものを作っておく
            oldStoryArray = []
            targetBulk = RealmStoryBulk()
            targetBulk.id = CreateUniqueBulkID(novelID: novelID, chapterNumber: chapterNumber)
            targetBulk.chapterNumber = StoryIDToChapterNumber(storyID: targetBulk.id)
            targetBulk.novelID = novelID
            targetBulk.isDeleted = false
        }

        // [ChapterNumber:Story] というものを作ってそこで古いもので上書きしたStoryArrayを作る
        var newStorySet:[Int:Story] = [:]
        for story in storyArray {
            if CalcBulkChapterNumber(chapterNumber: story.chapterNumber) != targetBulk.chapterNumber { continue }
            newStorySet[story.chapterNumber] = story
        }
        for story in oldStoryArray {
            newStorySet[story.chapterNumber] = story
        }
        // その古いものが優先されたStoryArrayでBulkを更新する
        let newStoryArray = newStorySet.keys.sorted().compactMap({newStorySet[$0]})
        RealmStoryBulk.bulkStoryArrayCacheID = nil
        RealmStoryBulk.bulkStoryArrayCache = nil
        RealmStoryBulk.storyCache = nil
        targetBulk.OverrideStoryListAsset(storyArray: newStoryArray)
        realm.add(targetBulk, update: .modified)
        return newStoryArray.last
    }
    // storyArray をDBに保存します。ただし、指定した novelID 以外のStoryは無視されます。
    // bulk の中にchapterの抜けがあっても気にせず単にsortしたものを入れます。
    // 追加されたStoryのうち最後のもののChapterNumberを返します。
    // なお、同じStoryID(chapterNumber)に既に保存されているものがある場合、そちら(既存のもの)が優先され、指定したStoryは無視されます
    @discardableResult
    static func SetStoryArrayWith_new2(realm:Realm, novelID:String, storyArray:[Story]) -> Story? {
        let storyArray = storyArray.filter({$0.novelID == novelID}).sorted { $0.chapterNumber < $1.chapterNumber }
        var bulkStoryArray:[Story] = []
        var currentBulkId = -1
        var lastStory:Story? = nil
        for story in storyArray {
            let bulkID = CalcBulkChapterNumber(chapterNumber: story.chapterNumber)
            if currentBulkId != bulkID, let firstStory = bulkStoryArray.first {
                let lastStoryRet = SetStoryArrayOneBulkWith(realm: realm, novelID: firstStory.novelID, chapterNumber: currentBulkId + 1, storyArray: bulkStoryArray)
                bulkStoryArray = []
                if let lastStoryRet = lastStoryRet {
                    lastStory = lastStoryRet
                }
            }
            currentBulkId = bulkID
            bulkStoryArray.append(story)
        }
        if currentBulkId >= 0, let firstStory = bulkStoryArray.first {
            let lastStoryRet = SetStoryArrayOneBulkWith(realm: realm, novelID: firstStory.novelID, chapterNumber: currentBulkId + 1, storyArray: bulkStoryArray)
            if lastStoryRet != nil {
                lastStory = lastStoryRet
            }
        }
        return lastStory
    }
    
    /// Story を複数同時に登録する場合に使います。
    /// 注意: storyArray は chapterNumber が小さい順に sort されており、かつ、chapterNumber に抜けが無い事が必要です。
    /// SetStoryArrayWith() 内部ではその事実を"確認しません"。
    static func SetStoryArrayWith_old(realm:Realm, storyArray:[Story]) {
        var index = 0
        while storyArray.count > index {
            let story = storyArray[index]
            if let cachedStory = storyCache, cachedStory.chapterNumber == story.chapterNumber && cachedStory.novelID == story.novelID {
                storyCache = story
            }
            let novelID = story.novelID
            let chapterNumber = story.chapterNumber
            let bulkOptional = SearchStoryBulkWith(realm: realm, novelID: novelID, chapterNumber: chapterNumber)
            let length = min(storyArray.count - index, bulkCount)
            var targetStoryArray = Array(storyArray[index ..< index + length])
            if length < bulkCount, let bulk = bulkOptional, let currentStoryArray = bulk.LoadStoryArray() {
                var tmpStoryArray:[Story] = []
                var lastChapterNumber = chapterNumber - 1
                for story in currentStoryArray {
                    if story.chapterNumber == chapterNumber {
                        break
                    }
                    tmpStoryArray.append(story)
                    lastChapterNumber = story.chapterNumber
                }
                if lastChapterNumber != chapterNumber - 1 {
                    AppInformationLogger.AddLog(message: "WARN: chapterNumber が期待していない値になっている。(既にある奴の末尾: \(lastChapterNumber), 追加される奴の先頭: \(chapterNumber), bulk.chapterNumber: \(bulk.chapterNumber), currentStoryArray.count: \(currentStoryArray.count)", appendix: ["stackTrace":NiftyUtility.GetStackTrace()], isForDebug: true)
                }
                tmpStoryArray.append(contentsOf: targetStoryArray)
                targetStoryArray = tmpStoryArray
            }
            let bulk:RealmStoryBulk
            if let originalBulk = bulkOptional {
                bulk = originalBulk
                if let cachedBulkID = bulkStoryArrayCacheID, cachedBulkID == bulk.id {
                    bulkStoryArrayCacheID = nil
                    bulkStoryArrayCache = nil
                }
            }else{
                bulk = RealmStoryBulk()
                bulk.id = CreateUniqueBulkID(novelID: novelID, chapterNumber: story.chapterNumber)
                bulk.novelID = novelID
                bulk.chapterNumber = StoryIDToChapterNumber(storyID: bulk.id)
            }
            bulk.OverrideStoryListAsset(storyArray: Array(targetStoryArray))
            realm.add(bulk, update: .modified)
            index += length
        }
    }
    
    /// Story を一つづつ登録する場合に使いますが、こちらは Realm.write で囲った物から呼び出される事を期待しています。
    /// 逆に言うと、Realm の write transaction を内部で呼び出しませんので、外部で呼び出す必要があります。
    static func SetStoryWith(realm:Realm, story:Story) {
        let novelID = story.novelID
        if story.chapterNumber <= 0 {
            print("story.chapterNumber <= 0! \(story.chapterNumber)")
        }
        if let cachedStory = storyCache, cachedStory.chapterNumber == story.chapterNumber && cachedStory.novelID == story.novelID {
            storyCache = story
        }
        if let bulk = SearchStoryBulkWith(realm: realm, novelID: novelID, chapterNumber: story.chapterNumber) {
            if let cachedBulkID = bulkStoryArrayCacheID, cachedBulkID == bulk.id {
                bulkStoryArrayCacheID = nil
                bulkStoryArrayCache = nil
            }
            var storyArray:[Story]
            if var storyArrayTmp = bulk.LoadStoryArray() {
                let bulkIndex = (story.chapterNumber - 1) % bulkCount
                if bulkIndex >= 0 && storyArrayTmp.count > bulkIndex {
                    storyArrayTmp[bulkIndex] = story
                }else{
                    if bulkIndex != storyArrayTmp.count {
                        print("WARN: 未来の chapter が追加されている？")
                    }
                    storyArrayTmp.append(story)
                }
                storyArray = storyArrayTmp
            }else{
                // bulk.storyListAsset からの読み込みに失敗したので空であったと仮定して1つ目として入れる
                storyArray = [story]
            }
            bulk.OverrideStoryListAsset(storyArray: storyArray)
            realm.add(bulk, update: .modified)
        }else{
            // bulk が無いので作る
            let bulk = RealmStoryBulk()
            bulk.id = CreateUniqueBulkID(novelID: novelID, chapterNumber: story.chapterNumber)
            bulk.novelID = novelID
            bulk.chapterNumber = StoryIDToChapterNumber(storyID: bulk.id)
            if (story.chapterNumber - 1) != bulk.chapterNumber {
                BehaviorLogger.AddLog(description: "WARN: 未来の chapter が追加されている。ここで追加されるのは bulk の ID にある chapterNumber と差がないもののはずです。", data: ["novelID": bulk.novelID, "bulkChapterNumber": bulk.chapterNumber, "bulkID": bulk.id])
            }
            bulk.OverrideStoryListAsset(storyArray: [story])
            realm.add(bulk, update: .modified)
        }
    }
    
    static func RemoveLastStoryWith(realm:Realm, novelID:String, checkTargetStoryID:String?) {
        guard let lastStoryBulk = realm.objects(RealmStoryBulk.self).filter("isDeleted = FALSE AND novelID = %@", novelID).sorted(byKeyPath: "chapterNumber", ascending: true).last else { return }
        guard var storyArray = lastStoryBulk.LoadStoryArray() else {
            print("WARN: RemoveLastStoryWith() LoadStoryArray() failed.")
            return
        }
        if let checkTargetStoryID = checkTargetStoryID, let story = storyArray.last, story.storyID != checkTargetStoryID {
            return
        }
        if let lastStory = storyArray.last, let cachedStory = storyCache, cachedStory.chapterNumber == lastStory.chapterNumber && cachedStory.novelID == lastStory.novelID {
            storyCache = nil
        }
        if let cachedBulkID = bulkStoryArrayCacheID, cachedBulkID == lastStoryBulk.id {
            bulkStoryArrayCacheID = nil
            bulkStoryArrayCache = nil
        }
        
        if storyArray.count <= 1 {
            realm.delete(lastStoryBulk)
        }else{
            storyArray.removeLast()
            lastStoryBulk.OverrideStoryListAsset(storyArray: storyArray)
            realm.add(lastStoryBulk, update: .modified)
        }
    }
    static func RemoveLastStoryWithCheckWith(realm: Realm, storyID:String) {
        RemoveLastStoryWith(realm: realm, novelID: StoryIDToNovelID(storyID: storyID), checkTargetStoryID: storyID)
    }
    static func RemoveAllStoryWith(realm:Realm, novelID:String) {
        if let cachedStory = storyCache, cachedStory.novelID == novelID {
            storyCache = nil
        }
        bulkStoryArrayCacheID = nil
        bulkStoryArrayCache = nil
        let storyBulkArray = realm.objects(RealmStoryBulk.self).filter("isDeleted = false AND novelID= %@", novelID).sorted(byKeyPath: "chapterNumber", ascending: true)
        realm.delete(storyBulkArray)
    }
    // 指定された storyID を含み、それ以降のStoryを全て削除します。
    static func RemoveStoryChapterAndAfterWith(realm: Realm, storyID:String) {
        let novelID = StoryIDToNovelID(storyID: storyID)
        if let cachedStory = storyCache, cachedStory.novelID == novelID {
            storyCache = nil
        }
        bulkStoryArrayCacheID = nil
        bulkStoryArrayCache = nil
        let storyBulkArray = realm.objects(RealmStoryBulk.self).filter("isDeleted = false AND novelID= %@", novelID).sorted(byKeyPath: "chapterNumber", ascending: true)
        let chapterNumber = StoryIDToChapterNumber(storyID: storyID)
        let bulkChapterNumber = CalcBulkChapterNumber(chapterNumber: chapterNumber)
        var isNeedDelete = false
        for storyBulk in storyBulkArray {
            if storyBulk.chapterNumber == bulkChapterNumber {
                isNeedDelete = true
                if bulkChapterNumber == chapterNumber {
                    // bulkChapterNumber が chapterNumber と同じという事は、その bulk は削除して良い。
                    realm.delete(storyBulk)
                    continue
                }
                if var storyArray = storyBulk.LoadStoryArray() {
                    while storyArray.last?.chapterNumber != chapterNumber {
                        storyArray.removeLast()
                    }
                    if storyArray.last?.chapterNumber == chapterNumber {
                        storyArray.removeLast()
                    }
                    storyBulk.OverrideStoryListAsset(storyArray: storyArray)
                    realm.add(storyBulk, update: .modified)
                }
            }
            if isNeedDelete {
                realm.delete(storyBulk)
                continue
            }
        }
        if let novel = RealmNovel.SearchNovelWith(realm: realm, novelID: novelID) {
            if chapterNumber > 1 {
                novel.m_lastChapterStoryID = CreateUniqueID(novelID: novelID, chapterNumber: chapterNumber - 1)
            }
            realm.add(novel, update: .modified)
        }
    }
    
    // story.storyID で指定される位置に story を挿入します。
    // story.storyID で表される story 以降(story.storyIDで指定された物を含む) の物は storyID が +1 されます。
    #if !os(watchOS) // 何故かここを watchOS でビルドしようとすると abort(6) とかで失敗する(´・ω・`)
    static func InsertStoryWith(realm:Realm, story:Story) -> Bool {
        // bulk に story をねじ込みます。
        // bulk に元々入っていた story のうち、story 以降(story.storyIDで指定された物を含む) の物は storyID が +1 されます。
        // bulk に収まりきらなかった story があった場合、返り値の二番目に添えられます(storyIDは新しい物に書き換えられています)
        // bulk が対象の bulk でなかったり、story.storyID よりも前の storyID の story がない場合など
        // 不正な追加がなされようとした場合には (nil, 未定義) を返します
        func insertStoryTo(prevStoryArray:[Story]?, story:Story) -> ([Story]?, Story?) {
            let bulkStoryID_Target = CreateUniqueBulkID(novelID: story.novelID, chapterNumber: story.chapterNumber)
            var resultStoryArray:[Story] = []
            var isHit:Bool = false
            if (prevStoryArray?.count ?? 0) <= 0 && (story.chapterNumber % bulkCount) == 1 {
                return ([story], nil)
            }
            guard let prevStoryArray = prevStoryArray else { return (nil, nil) }
            for var currentStory in prevStoryArray {
                let bulkStoryID_Current = CreateUniqueBulkID(novelID: currentStory.novelID, chapterNumber: currentStory.chapterNumber)
                guard bulkStoryID_Target == bulkStoryID_Current else { return (nil, nil) }
                if currentStory.storyID == story.storyID {
                    resultStoryArray.append(story)
                    isHit = true
                }
                if currentStory.chapterNumber >= story.chapterNumber {
                    currentStory.chapterNumber += 1
                }
                resultStoryArray.append(currentStory)
            }
            if isHit == false, let lastChapterNumber = resultStoryArray.last?.chapterNumber, lastChapterNumber + 1 == story.chapterNumber {
                resultStoryArray.append(story)
                isHit = true
            }
            guard isHit == true else { return (nil, nil) }
            var kickOutStory:Story? = nil
            if resultStoryArray.count > bulkCount {
                kickOutStory = resultStoryArray.popLast()
            }
            return (resultStoryArray, kickOutStory)
        }
        var targetStory:Story? = story
        while let targetStoryUnwrapped = targetStory {
            let targetBulk = SearchStoryBulkWith(realm: realm, storyID: targetStoryUnwrapped.storyID)
            if targetBulk == nil && targetStoryUnwrapped.chapterNumber > bulkCount && SearchStoryBulkWith(realm: realm, storyID: CreateUniqueBulkID(novelID: targetStoryUnwrapped.novelID, chapterNumber: targetStoryUnwrapped.chapterNumber - bulkCount)) == nil {
                // 指定された story が入る bulk が無くて、
                // その一つ前の bulk もない場合は insert しちゃ駄目
                return false
            }
            let (storyArray, kickOutStory) = insertStoryTo(prevStoryArray: targetBulk?.LoadStoryArray() ?? nil, story: targetStoryUnwrapped)
            guard let storyArray = storyArray, storyArray.count > 0 else { return false }
            if let targetBulk = targetBulk {
                targetBulk.OverrideStoryListAsset(storyArray: storyArray)
                realm.add(targetBulk, update: .modified)
            }else{
                guard let story = storyArray.first else { return false }
                let bulk = RealmStoryBulk()
                bulk.id = CreateUniqueBulkID(novelID: story.novelID, chapterNumber: story.chapterNumber)
                bulk.novelID = story.novelID
                bulk.chapterNumber = StoryIDToChapterNumber(storyID: bulk.id)
                bulk.OverrideStoryListAsset(storyArray: Array(storyArray))
                realm.add(bulk, update: .modified)
            }
            targetStory = kickOutStory
        }
        if let novel = RealmNovel.SearchNovelWith(realm: realm, novelID: story.novelID) {
            novel.m_lastChapterStoryID = RealmStoryBulk.CreateUniqueID(novelID: novel.novelID, chapterNumber: RealmStoryBulk.StoryIDToChapterNumber(storyID: novel.m_lastChapterStoryID) + 1)
            novel.lastDownloadDate = Date(timeIntervalSinceNow: -1)
            novel.lastReadDate = Date(timeIntervalSinceNow: 0)
            realm.add(novel, update: .modified)
        }
        return true
    }
    #endif
    
    // Write transaction の中で使います
    static func RemoveStoryWith(realm:Realm, story:Story) -> Bool {
        // Read the stored data, not a previously cached chapter or bulk.
        storyCache = nil
        bulkStoryArrayCacheID = nil
        bulkStoryArrayCache = nil

        // LoadStoryArray() may fill the bulk cache while deleting chapters.
        // Clear it on every exit before the caller reloads the edited chapter.
        defer {
            storyCache = nil
            bulkStoryArrayCacheID = nil
            bulkStoryArrayCache = nil
        }

        guard var storyBulk = RealmStoryBulk.SearchStoryBulkWith(realm: realm, storyID: story.storyID) else { return false }
        var targetStory:Story? = story
        let targetNovelID = storyBulk.novelID
        while targetStory != nil {
            let nextBulk = RealmStoryBulk.SearchStoryBulkWith(realm: realm, novelID: storyBulk.novelID, chapterNumber: storyBulk.chapterNumber + RealmStoryBulk.bulkCount + 1)
            let nextBulkFirstStory:Story? = nextBulk?.LoadStoryArray()?.first
            guard let currentStoryArray = storyBulk.LoadStoryArray() else { return false }
            var updatedStoryArray:[Story] = []
            var chapterNumber = storyBulk.chapterNumber + 1
            for var story in currentStoryArray {
                if story.storyID == targetStory?.storyID { continue }
                story.chapterNumber = chapterNumber
                chapterNumber += 1
                updatedStoryArray.append(story)
            }
            if updatedStoryArray.count < RealmStoryBulk.bulkCount, let nextBulkFirstStory = nextBulkFirstStory {
                var tmpStory = nextBulkFirstStory.CreateDuplicateOne()
                tmpStory.chapterNumber = chapterNumber
                updatedStoryArray.append(tmpStory)
                targetStory = nextBulkFirstStory
            }else{
                targetStory = nil
            }
            
            // Realm write transaction が必要な部分
            if updatedStoryArray.count > 0 {
                storyBulk.OverrideStoryListAsset(storyArray: updatedStoryArray)
                realm.add(storyBulk, update: .modified)
            }else{
                realm.delete(storyBulk)
            }
            
            guard let nextBulk = nextBulk else { break }
            storyBulk = nextBulk
        }

        // Chapter keys after this point may now identify different stories.
        ManualDialoguePeopleCompletion.remove(realm,novelID:targetNovelID,from:story.chapterNumber)
        // RealmNovel で書き換わる部分をなんとかする
        // ここまで来たなら目標の Story は消えているので RealmNovel 側で保持している StoryID をその分をずらす必要がある
        if let novel = RealmNovel.SearchNovelWith(realm: realm, novelID: targetNovelID) {
            if let lastChapterNumber = novel.lastChapterNumber {
                novel.m_lastChapterStoryID = RealmStoryBulk.CreateUniqueID(novelID: targetNovelID, chapterNumber: lastChapterNumber - 1)
            }
            let readingChapterStoryID = novel.m_readingChapterStoryID
            if readingChapterStoryID == story.storyID {
                novel.m_readingChapterStoryID = ""
            }else{
                let readingChapterNumber = RealmStoryBulk.StoryIDToChapterNumber(storyID: readingChapterStoryID)
                if readingChapterNumber >= story.chapterNumber {
                    novel.m_readingChapterStoryID = RealmStoryBulk.CreateUniqueID(novelID:  targetNovelID, chapterNumber: readingChapterNumber - 1)
                }
            }
            realm.add(novel, update: .modified)
        }

        return true
    }
    
    static func SearchStoryBulkWith(realm:Realm, novelID:String, chapterNumber:Int) -> RealmStoryBulk? {
        //realm.refresh()
        let chapterNumberBulk = CalcBulkChapterNumber(chapterNumber: chapterNumber)
        //print("SearchStoryBulkWith(\"\(novelID)\", \"\(chapterNumber)\")")
        return realm.objects(RealmStoryBulk.self).filter("isDeleted = false AND novelID = %@ AND chapterNumber = %@", novelID, chapterNumberBulk).first
    }
    
    static func SearchStoryBulkWith(realm:Realm, storyID:String) -> RealmStoryBulk? {
        let novelID = StoryIDToNovelID(storyID: storyID)
        let chapterNumber = StoryIDToChapterNumber(storyID: storyID)
        return SearchStoryBulkWith(realm: realm, novelID: novelID, chapterNumber: chapterNumber)
    }
    static func SearchStoryBulkWith(realm: Realm, novelID:String) -> Results<RealmStoryBulk>?{
        print("SearchStoryBulk(\"\(novelID)\")")
        return realm.objects(RealmStoryBulk.self).filter("isDeleted = false AND novelID = %@", novelID).sorted(byKeyPath: "chapterNumber", ascending: true)
    }
    
    static func StoryBulkArrayToStory(storyArray:[Story], chapterNumber: Int) -> Story? {
        let bulkIndex = (chapterNumber - 1) % bulkCount
        if bulkIndex >= 0, bulkIndex < storyArray.count {
            let storyAtIndex = storyArray[bulkIndex]
            if storyAtIndex.chapterNumber == chapterNumber {
                return storyAtIndex
            }
        }
        // 歯抜け(ギャップ)のある bulk では index がズレる/範囲外になるため走査でフォールバックする。
        // (範囲外で即 nil を返すと、配列内に該当章があっても見つけられず、歯抜け補完DLで
        //  キャッシュ済み章のスキップが不発になり既存章を無駄に再フェッチしてしまう問題があった。)
        return storyArray.first(where: { $0.chapterNumber == chapterNumber })
    }

    static func FindLastCachedStoryChapterWith(realm:Realm, novelID:String, chapterNumber:Int) -> (chapterNumber:Int, storyURL:URL?)? {
        guard chapterNumber > 0 else { return nil }
        MemoryTraceLogger.Add("FindLastCachedStoryChapterWith begin novelID=\(novelID) startChapter=\(chapterNumber)")
        var currentChapter = chapterNumber
        guard let firstBulk = SearchStoryBulkWith(realm: realm, novelID: novelID, chapterNumber: currentChapter),
              let firstStoryArray = firstBulk.LoadStoryArray(),
              StoryBulkArrayToStory(storyArray: firstStoryArray, chapterNumber: currentChapter) != nil else {
            MemoryTraceLogger.Add("FindLastCachedStoryChapterWith first_chapter_missing novelID=\(novelID) startChapter=\(chapterNumber)")
            return nil
        }
        var currentBulk = firstBulk
        var currentStoryArray = firstStoryArray
        var currentStoryURL:URL? = nil

        while true {
            let nextChapter = currentChapter + 1
            let nextBulkChapterNumber = CalcBulkChapterNumber(chapterNumber: nextChapter)
            if currentBulk.chapterNumber != nextBulkChapterNumber {
                guard let nextBulk = SearchStoryBulkWith(realm: realm, novelID: novelID, chapterNumber: nextChapter),
                      let nextStoryArray = nextBulk.LoadStoryArray() else {
                    break
                }
                currentBulk = nextBulk
                currentStoryArray = nextStoryArray
            }
            guard let nextStory = StoryBulkArrayToStory(storyArray: currentStoryArray, chapterNumber: nextChapter),
                  let nextURL = URL(string: nextStory.url) else {
                break
            }
            currentChapter = nextChapter
            currentStoryURL = nextURL
        }
        let resultURL = currentStoryURL?.absoluteString ?? "nil"
        MemoryTraceLogger.Add("FindLastCachedStoryChapterWith end novelID=\(novelID) startChapter=\(chapterNumber) endChapter=\(currentChapter) storyURL=\(resultURL)")
        return (currentChapter, currentStoryURL)
    }
    
    static func SearchStoryWith(realm:Realm, novelID:String, chapterNumber:Int, onLookup: ((String) -> Void)? = nil) -> Story? {
        if let cachedStory = storyCache, cachedStory.novelID == novelID && cachedStory.chapterNumber == chapterNumber {
            onLookup?("singleStoryCache")
            MemoryTraceLogger.Add("SearchStoryWith story_cache_hit novelID=\(novelID) chapter=\(chapterNumber)")
            return cachedStory
        }
        MemoryTraceLogger.Add("SearchStoryWith begin novelID=\(novelID) chapter=\(chapterNumber)")
        guard let bulk = SearchStoryBulkWith(realm: realm, novelID: novelID, chapterNumber: chapterNumber), let storyArray = bulk.LoadStoryArray() else { return nil }
        //print("bulk.LoadStoryArray(): storyArray.count \(storyArray.count)")
        if let story = StoryBulkArrayToStory(storyArray: storyArray, chapterNumber: chapterNumber) {
            storyCache = story
            MemoryTraceLogger.Add("SearchStoryWith hit novelID=\(novelID) chapter=\(chapterNumber) bulkID=\(bulk.id)")
            return story
        }
        onLookup?("notInBulk")
        MemoryTraceLogger.Add("SearchStoryWith miss novelID=\(novelID) chapter=\(chapterNumber) bulkID=\(bulk.id)")
        return nil
    }
    static func SearchStoryWith(realm:Realm, storyID:String) -> Story? {
        return SearchStoryWith(realm:realm, novelID: StoryIDToNovelID(storyID: storyID), chapterNumber: StoryIDToChapterNumber(storyID: storyID))
    }

    static func FindMissingOrLastPreviousStoryWith(realm:Realm, novelID: String) -> Story? {
        return AnalyzeStorySequenceFor(realm: realm, novelID: novelID).continuousLastStory
    }

    static func AnalyzeStorySequenceFor(realm:Realm, novelID:String, observe: ((NovelDownloadDiagnosticEvent) -> Void)? = nil) -> (count: Int, lastChapterNumber: Int, overallLastStory: Story?, continuousLastStory: Story?, unreadableBulkFirstChapter: Int?) {
        guard let bulkList = SearchStoryBulkWith(realm: realm, novelID: novelID) else {
            return (0, -1, nil, nil, nil)
        }
        var count:Int = 0
        var lastChapterNumber:Int = -1
        var overallLastStory:Story? = nil
        var continuousLastStory:Story? = nil
        var prevChapter:Int? = nil
        var foundMissingChapter = false
        var unreadableBulkFirstChapter: Int?

        for bulk in bulkList {
            var shouldStop = false
            autoreleasepool {
                var failure: String?
                guard let storyArray = bulk.LoadStoryArray(onFailure: { failure = $0 }) else {
                    if observe != nil {
                        var numbers = ["first": bulk.chapterNumber + 1]
                        if let asset = bulk.storyListAsset {
                            numbers["fileExistsAfterRead"] = FileManager.default.fileExists(atPath: asset.filePath.path) ? 1 : 0
                            numbers["fileBytesAfterRead"] = (try? asset.filePath.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
                        }
                        observe?(.init("scanReadFailed", numbers, status: failure))
                    }
                    unreadableBulkFirstChapter = bulk.chapterNumber + 1
                    shouldStop = true
                    return
                }
                count += storyArray.count
                if let currentLastStory = storyArray.last {
                    overallLastStory = currentLastStory
                    lastChapterNumber = currentLastStory.chapterNumber
                }
                for story in storyArray {
                    if story.chapterNumber != (prevChapter ?? 0) + 1 {
                        observe?(.init("scanGap", ["first": bulk.chapterNumber + 1, "expected": (prevChapter ?? 0) + 1,
                            "observed": story.chapterNumber, "decodedCount": storyArray.count],
                            chapters: Array(storyArray.prefix(100).map(\.chapterNumber))))
                        foundMissingChapter = true
                        shouldStop = true
                        break
                    }
                    prevChapter = story.chapterNumber
                    if foundMissingChapter == false {
                        continuousLastStory = story
                    }
                }
            }
            if shouldStop {
                break
            }
        }
        return (count, lastChapterNumber, overallLastStory, continuousLastStory, unreadableBulkFirstChapter)
    }
    
    // 対象の小説について保存されている Story の個数と最後のStoryの chapterNumber のタプルを返します
    static func CountStoryFor(realm:Realm, novelID:String) -> (Int, Int, Story?) {
        let result = AnalyzeStorySequenceFor(realm: realm, novelID: novelID)
        return (result.count, result.lastChapterNumber, result.overallLastStory)
    }
    
    static func GetAllChapterNumberFor(realm: Realm, novelID:String) -> [[Int]] {
        var result:[[Int]] = []
        let storyBulkArray = realm.objects(RealmStoryBulk.self).filter("isDeleted = false AND novelID = %@", novelID).sorted(byKeyPath: "chapterNumber", ascending: true)
        for storyBulk in storyBulkArray {
            autoreleasepool {
                if let storyArray = storyBulk.LoadStoryArray() {
                    let chapterNumberArray = storyArray.map({$0.chapterNumber})
                    result.append(chapterNumberArray)
                }else{
                    print("WARN: SearchAllStoryFor LoadStoryArray() failed in \(storyBulk.id)")
                }
            }
        }
        return result
    }
    
    static func SearchAllStoryBulkFor(realm: Realm, novelID:String, iterate:((RealmStoryBulk)->Void)){
        autoreleasepool {
            let storyBulkArray = realm.objects(RealmStoryBulk.self).filter("isDeleted = false AND novelID = %@", novelID).sorted(byKeyPath: "chapterNumber", ascending: true)
            for storyBulk in storyBulkArray {
                autoreleasepool {
                    iterate(storyBulk)
                }
            }
        }
    }

    static func SearchAllStoryFor(realm: Realm, novelID:String, filterFunc:((Story)->Bool)? = nil, iterate:((Story)->Void)) {
        print("SearchAllStoryFor(\"\(novelID)\")")
        let storyBulkArray = realm.objects(RealmStoryBulk.self).filter("isDeleted = false AND novelID = %@", novelID).sorted(byKeyPath: "chapterNumber", ascending: true)
        for storyBulk in storyBulkArray {
            autoreleasepool {
            if let storyArray = storyBulk.LoadStoryArray() {
                    for story in storyArray {
                        if let filterFunc = filterFunc, filterFunc(story) == false {
                            continue
                        }
                        iterate(story)
                    }
                }else{
                    print("WARN: SearchAllStoryFor LoadStoryArray() failed in \(storyBulk.id)")
                }
            }
        }
    }
    /*
    static func SearchAllStoryFor(realm: Realm, novelID:String) -> [Story]? {
        print("SearchAllStoryFor(\"\(novelID)\")")
        let storyBulkArray = realm.objects(RealmStoryBulk.self).filter("isDeleted = false AND novelID = %@", novelID).sorted(byKeyPath: "chapterNumber", ascending: true)
        var result = [Story]()
        for storyBulk in storyBulkArray {
            if let storyArray = storyBulk.LoadStoryArray() {
                result.append(contentsOf: storyArray)
            }else{
                print("WARN: SearchAllStoryFor LoadStoryArray() failed in \(storyBulk.id)")
            }
        }
        return result
    }*/
    
    static func GetAllObjectsWith(realm: Realm) -> Results<RealmStoryBulk>? {
        return realm.objects(RealmStoryBulk.self).filter("isDeleted = false")
    }
    
    override class func primaryKey() -> String? {
        return "id"
    }
    
    override static func indexedProperties() -> [String] {
        return ["novelID", "chapterNumber", "isDeleted"]
    }
}
extension RealmStoryBulk: CKRecordConvertible {
}
extension RealmStoryBulk: IceCreamTracksAssetUpload {}
extension RealmStoryBulk: CKRecordRecoverable {
}
extension RealmStoryBulk: CanWriteIsDeleted {
}

/// Observe the actual inbound operation, not Realm notifications (which can coalesce
/// local edits and remote writes). IceCream still performs the original apply/delete.
final class StoryBulkDiagnosticSyncObject: IceCreamProtectedAssetReceiver {
    private let base: SyncObject<RealmStoryBulk, Object, Object, Object>
    private static let installTransportObserver: Void = {
        IceCreamStoryBulkTransportDiagnostics.setObserver { event in
            let novelID = RealmStoryBulk.StoryIDToNovelID(storyID: event.recordID.recordName)
            let first = RealmStoryBulk.StoryIDToChapterNumber(storyID: event.recordID.recordName) + 1
            var info = ["first": first, "operation": event.operation]
            info["ckCode"] = event.cloudKitCode
            info["serverModifiedEpochMs"] = event.modifiedAt.map { Int($0.timeIntervalSince1970 * 1000) }
            info["serverRevision"] = event.changeTag.map { NovelDownloadDiagnosticTrace.assetRevision(Data($0.utf8)) }
            NovelDownloadDiagnosticTrace.recordSyncEvent(novelID: novelID,
                event: .init("iceCreamTransport", info, status: event.phase))
        }
    }()
    var pipeToEngine: (([CKRecord], [CKRecord.ID]) -> Void)?

    init(configuration: Realm.Configuration) {
        _ = Self.installTransportObserver
        base = SyncObject(realmConfiguration: configuration, type: RealmStoryBulk.self, protectLocalAssetWrites: true)
        base.pipeToEngine = { [weak self] records, deletes in
            guard let send = self?.pipeToEngine else { return }
            for record in records {
                let (novelID, numbers) = Self.diagnosticMetadata(record)
                NovelDownloadDiagnosticTrace.recordSyncEvent(novelID: novelID, event: .init("cloudUploadQueued", numbers))
            }
            for id in deletes {
                let novelID = RealmStoryBulk.StoryIDToNovelID(storyID: id.recordName)
                let first = RealmStoryBulk.StoryIDToChapterNumber(storyID: id.recordName) + 1
                NovelDownloadDiagnosticTrace.recordSyncEvent(novelID: novelID, event: .init("cloudDeleteQueued", ["first": first]))
            }
            send(records, deletes)
        }
    }

    var recordType: String { base.recordType }
    var zoneID: CKRecordZone.ID { base.zoneID }
    var zoneChangesToken: CKServerChangeToken? {
        get { base.zoneChangesToken }
        set { base.zoneChangesToken = newValue }
    }
    var isCustomZoneCreated: Bool {
        get { base.isCustomZoneCreated }
        set { base.isCustomZoneCreated = newValue }
    }
    func registerLocalDatabase() { base.registerLocalDatabase() }
    func cleanUp() { base.cleanUp() }
    func resolvePendingRelationships() { base.resolvePendingRelationships() }
    func pushLocalObjectsToCloudKit() { base.pushLocalObjectsToCloudKit() }

    func add(record: CKRecord) {
        do { try apply(record: record) } catch { print("IceCream story bulk apply failed: \(error)") }
    }

    func delete(recordID: CKRecord.ID) {
        do { try applyDeletion(recordID: recordID) } catch { print("IceCream story bulk deletion failed: \(error)") }
    }

    private static func diagnosticMetadata(_ record: CKRecord) -> (String, [String: Int]) {
        let baseChapter = (record["chapterNumber"] as? NSNumber)?.intValue
            ?? RealmStoryBulk.StoryIDToChapterNumber(storyID: record.recordID.recordName)
        let novelID = record["novelID"] as? String ?? RealmStoryBulk.StoryIDToNovelID(storyID: record.recordID.recordName)
        var numbers = ["first": baseChapter + 1]
        numbers["serverModifiedEpochMs"] = record.modificationDate.map { Int($0.timeIntervalSince1970 * 1000) }
        numbers["serverCreatedEpochMs"] = record.creationDate.map { Int($0.timeIntervalSince1970 * 1000) }
        numbers["serverRevision"] = record.recordChangeTag.map { NovelDownloadDiagnosticTrace.assetRevision(Data($0.utf8)) }
        numbers["markedDeleted"] = (record["isDeleted"] as? NSNumber)?.intValue
        if let url = (record["storyListAsset"] as? CKAsset)?.fileURL {
            numbers["assetBytes"] = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
        }
        numbers["assetFieldPresent"] = record["storyListAsset"] is CKAsset ? 1 : 0
        return (novelID, numbers)
    }

    func apply(record: CKRecord) throws {
        let (novelID, numbers) = Self.diagnosticMetadata(record)
        try observeReceive(novelID: novelID, kind: "cloudReceive", numbers: numbers) {
            try base.apply(record: record)
        }
    }

    func applyDeletion(recordID: CKRecord.ID) throws {
        let novelID = RealmStoryBulk.StoryIDToNovelID(storyID: recordID.recordName)
        let first = RealmStoryBulk.StoryIDToChapterNumber(storyID: recordID.recordName) + 1
        try observeReceive(novelID: novelID, kind: "cloudDelete", numbers: ["first": first]) {
            try base.applyDeletion(recordID: recordID)
        }
    }

    func applyReconciledAsset(record: CKRecord, revision: UUID) throws {
        let (novelID, numbers) = Self.diagnosticMetadata(record)
        try observeReceive(novelID: novelID, kind: "cloudReceiveReconciled", numbers: numbers) {
            try base.applyReconciledAsset(record: record, revision: revision)
        }
    }

    func applyReconciledAssetDeletion(recordID: CKRecord.ID, revision: UUID) throws {
        let novelID = RealmStoryBulk.StoryIDToNovelID(storyID: recordID.recordName)
        let first = RealmStoryBulk.StoryIDToChapterNumber(storyID: recordID.recordName) + 1
        try observeReceive(novelID: novelID, kind: "cloudDeleteReconciled", numbers: ["first": first]) {
            try base.applyReconciledAssetDeletion(recordID: recordID, revision: revision)
        }
    }

    private func observeReceive(novelID: String, kind: String, numbers: [String: Int], _ apply: () throws -> Void) throws {
        let start = NovelDownloadDiagnosticEvent(kind, numbers, status: "started")
        NovelDownloadDiagnosticTrace.recordSyncEvent(novelID: novelID, event: start)
        do {
            try apply()
            NovelDownloadDiagnosticTrace.recordSyncEvent(novelID: novelID, event: .init(kind, numbers, status: "applied"))
        } catch let error as IceCreamAssetReceiveDeferred {
            NovelDownloadDiagnosticTrace.recordSyncEvent(novelID: novelID, event: .init(kind, numbers, status: "localWriteProtected"))
            throw error
        } catch {
            // CloudKit code alone is safe; descriptions and userInfo can contain record IDs.
            var failure = numbers
            if (error as NSError).domain == CKErrorDomain { failure["cloudErrorCode"] = (error as NSError).code }
            NovelDownloadDiagnosticTrace.recordSyncEvent(novelID: novelID, event: .init(kind, failure, status: "failed"))
            throw error
        }
    }
}

@objc enum NovelType: Int {
    case URL = 1
    case UserCreated = 2
}

@objc final class RealmNovel : Object, Identifiable {
    @objc dynamic var novelID : String = RealmNovel.CreateUniqueID() // novelID は primary key です。
    @objc dynamic var isDeleted: Bool = false
    @objc dynamic var m_type : Int = NovelType.URL.rawValue
    @objc dynamic var writer : String = ""
    @objc dynamic var title : String = ""
    @objc dynamic var url : String = ""
    @objc dynamic var createdDate : Date = Date()
    //@objc dynamic var likeLevel : Int8 = 0
    @objc dynamic var isNeedSpeechAfterDelete : Bool = false
    @objc dynamic var defaultSpeakerID : String = ""
    @objc dynamic var dialogueDetectionRuleRaw: String = ""
    @objc dynamic var isNotNeedUpdateCheck: Bool = false

    // RealmStory等 に保存していて参照時にはそこから生成しようと思ったのだけれどアホみたいに遅いのでこちらに保存するようにします。
    @objc dynamic var m_lastChapterStoryID : String = ""
    @objc dynamic var lastDownloadDate : Date = Date()
    @objc dynamic var m_readingChapterStoryID : String = ""
    @objc dynamic var lastReadDate : Date = Date(timeIntervalSince1970: 0)
    let downloadDateArray = List<Date>()
    @objc dynamic var m_readingChapterReadingPoint : Int = 0
    @objc dynamic var m_readingChapterContentCount : Int = 0
    
    var id:String { get {return novelID} }

    var type : NovelType {
        get {
            return NovelType(rawValue: self.m_type) ?? NovelType.UserCreated
        }
        set {
            self.m_type = newValue.rawValue
        }
    }
    
    func RemoveRealmLink() -> RealmNovel {
        let obj = RealmNovel()
        obj.novelID = novelID
        obj.isDeleted = isDeleted
        obj.m_type = m_type
        obj.writer = writer
        obj.title = title
        obj.url = url
        obj.createdDate = createdDate
        obj.isNeedSpeechAfterDelete = isNeedSpeechAfterDelete
        obj.defaultSpeakerID = defaultSpeakerID
        obj.dialogueDetectionRuleRaw = dialogueDetectionRuleRaw
        obj.m_lastChapterStoryID = m_lastChapterStoryID
        obj.lastDownloadDate = lastDownloadDate
        obj.m_readingChapterStoryID = m_readingChapterStoryID
        obj.lastReadDate = lastReadDate
        obj.downloadDateArray.removeAll()
        obj.downloadDateArray.append(objectsIn: downloadDateArray)
        obj.m_readingChapterReadingPoint = m_readingChapterReadingPoint
        obj.m_readingChapterContentCount = m_readingChapterContentCount
        return obj
    }
    
    func linkedSpeechModSettingsWith(realm:Realm) -> [RealmSpeechModSetting]? {
        return realm.objects(RealmSpeechModSetting.self).filter({ (speechModSetting) -> Bool in
            return !speechModSetting.isDeleted && speechModSetting.targetNovelIDArray.contains(self.novelID)
        })
    }
    func linkedSpeechSectionConfigsWith(realm:Realm) -> [RealmSpeechSectionConfig]? {
        return realm.objects(RealmSpeechSectionConfig.self).filter({ (speechSectionConfig) -> Bool in
            return !speechSectionConfig.isDeleted && speechSectionConfig.targetNovelIDArray.contains(self.novelID)
        })
    }
    func linkedDisplaySettingsWith(realm:Realm) -> [RealmDisplaySetting]? {
        return realm.objects(RealmDisplaySetting.self).filter({ (displaySetting) -> Bool in
            return !displaySetting.isDeleted && displaySetting.targetNovelIDArray.contains(self.novelID)
        })
    }
    func linkedTagsWith(realm:Realm) -> [RealmNovelTag]? {
        return realm.objects(RealmNovelTag.self).filter({ (novelTag) -> Bool in
            return !novelTag.isDeleted && novelTag.targetNovelIDArray.contains(self.novelID)
        })
    }
    func firstChapterWith(realm:Realm) -> Story? {
        return RealmStoryBulk.SearchStoryWith(realm: realm, storyID: RealmStoryBulk.CreateUniqueID(novelID: novelID, chapterNumber: 1))
    }
    func lastChapterWith(realm:Realm) -> Story? {
        return RealmStoryBulk.SearchStoryWith(realm: realm, storyID: self.m_lastChapterStoryID)
    }
    var lastChapterNumber : Int? {
        get {
            let chapterNumber = RealmStoryBulk.StoryIDToChapterNumber(storyID: m_lastChapterStoryID)
            if chapterNumber <= 0 {
                return nil
            }
            return chapterNumber
        }
    }
    func lastDownloadURLWith(realm:Realm) -> String? {
        return lastChapterWith(realm: realm)?.url
    }
    func readingChapterWith(realm:Realm) -> Story? {
        if self.m_readingChapterStoryID == "" { return nil }
        return RealmStoryBulk.SearchStoryWith(realm: realm, storyID: self.m_readingChapterStoryID)
    }
    var readingChapterNumber: Int? {
        get {
            let chapterNumber = RealmStoryBulk.StoryIDToChapterNumber(storyID: self.m_readingChapterStoryID)
            if chapterNumber <= 0 { return nil }
            return chapterNumber
        }
    }
    var isNewFlug: Bool {
        return lastDownloadDate > lastReadDate
    }
    
    func defaultSpeakerWith(realm:Realm) -> RealmSpeakerSetting? {
        if self.defaultSpeakerID.count <= 0 {
            return RealmGlobalState.GetInstanceWith(realm: realm)?.defaultSpeakerWith(realm: realm)
        }
        guard let obj = realm.object(ofType: RealmSpeakerSetting.self, forPrimaryKey: self.defaultSpeakerID) else { return nil }
        if obj.isDeleted { return nil }
        return obj
    }
    
    // 推測によるアップデート頻度。単位は1日に何章分ダウンロードされたのか(1日に1章なら1、10日に1章なら0.1、1日に3章なら3)。
    // 計算としては 章数 / (現在 - 直近から数えて10個前のものがダウンロードされた日付)[日] なので、最後にダウンロードされた日付が古くても評価は下がる。
    // 最初に1000件とかダウンロードされた小説が既に更新終了していたとしても、10件分しか効果がないので10日経つと1に、100日経てば0.1になる。
    static let updateFrequencyTargetCount = 10
    func updateFrequency(novelLikeOrder:List<String>)-> Double {
        var likeLevel:Int = 0
        if let likeOrderIndex = novelLikeOrder.index(of: self.novelID) {
            likeLevel = novelLikeOrder.count - likeOrderIndex
        }
        guard let targetDownloadDate = downloadDateArray.suffix(10).first else {
            return 1.0 / 60.0*60.0*24.0*30.0 // 未ダウンロードのものは30日に1度の頻度とする。
        }
        let count = Double(downloadDateArray.suffix(RealmNovel.updateFrequencyTargetCount).count)
        let diffTimeInSec = Date().timeIntervalSince1970 - targetDownloadDate.timeIntervalSince1970
        // likeLevel がある場合は updateFrequency を1日分早い感じにします。
        return count / (diffTimeInSec / (60.0*60.0*24)) + Double(likeLevel) * count
    }
    
    public static func CreateUniqueID() -> String {
        return "\(NovelSpeakerUtility.UserCreatedContentPrefix)\(NSUUID().uuidString)"
    }
    
    static func GetAllObjectsWith(realm: Realm) -> Results<RealmNovel>? {
        return realm.objects(RealmNovel.self).filter("isDeleted = false")
    }
    
    static func SearchNovelWith(realm:Realm, novelID:String) -> RealmNovel? {
        if let result = realm.object(ofType: RealmNovel.self, forPrimaryKey: novelID), result.isDeleted == false {
            return result
        }
        // 登録したばかりの小説は読み込めない場合があるみたいなので、refresh() してからもう一回やってみます
        realm.refresh()
        if let result = realm.object(ofType: RealmNovel.self, forPrimaryKey: novelID), result.isDeleted == false {
            return result.RemoveRealmLink()
        }
        return nil
    }

    static func SearchNovelWith(realm: Realm, novelIDArray:[String]) -> Results<RealmNovel>? {
        return realm.objects(RealmNovel.self).filter("novelID IN %@", novelIDArray)
    }
    
    @discardableResult
    static func AddNewNovelOnlyText(content:String, title:String) -> String {
        return RealmUtil.RealmBlock { (realm) -> String in
            let novel = RealmNovel()
            novel.type = .UserCreated
            novel.title = NovelSpeakerUtility.NormalizeNFC(title.trimmingCharacters(in: .whitespacesAndNewlines))
            novel.lastReadDate = Date(timeIntervalSince1970: 1)
            novel.lastDownloadDate = Date()
            var story = Story()
            story.novelID = novel.novelID
            story.chapterNumber = 1
            story.content = content.replacingOccurrences(of: "\u{00}", with: "")
            RealmUtil.WriteWith(realm: realm) { (realm) in
                RealmStoryBulk.SetStoryWith(realm: realm, story: story)
                novel.m_lastChapterStoryID = RealmStoryBulk.CreateUniqueID(novelID: novel.novelID, chapterNumber: 1)
                novel.AppendDownloadDate(realm: realm, date: novel.lastDownloadDate)
                realm.add(novel, update: .modified)
            }
            return novel.novelID
        }
    }
    static func AddNewNovelWithMultiplText(contents:[String], title:String) -> String {
        return RealmUtil.RealmBlock { (realm) -> String in
            let novel = RealmNovel()
            novel.type = .UserCreated
            novel.title = NovelSpeakerUtility.NormalizeNFC(title.trimmingCharacters(in: .whitespacesAndNewlines))
            novel.m_lastChapterStoryID = RealmStoryBulk.CreateUniqueID(novelID: novel.novelID, chapterNumber: contents.count)
            var chapterNumber = 1
            RealmUtil.WriteWith(realm: realm) { realm in
                for content in contents {
                    if content.count <= 0 { continue }
                    var story = Story()
                    story.novelID = novel.novelID
                    story.chapterNumber = chapterNumber
                    story.content = content.replacingOccurrences(of: "\u{00}", with: "")
                    RealmStoryBulk.SetStoryWith(realm: realm, story: story)
                    chapterNumber += 1
                    novel.AppendDownloadDate(realm: realm, date: Date())
                }
                realm.add(novel, update: .modified)
            }
            return novel.novelID
        }
    }
    // contentArray を1章目からのものとして上書きします。realm は Write で渡してください
    static func OverrideStoryContentArrayWith(realm:Realm, novelID:String, contentArray:[String]) -> Bool {
        guard let novel = RealmNovel.SearchNovelWith(realm: realm, novelID: novelID) else { return false }
        var chapterNumber = 1
        var storyArray:[Story] = []
        for content in contentArray {
            if content.count <= 0 { continue }
            var story = Story()
            story.novelID = novel.novelID
            story.chapterNumber = chapterNumber
            story.content = content.replacingOccurrences(of: "\u{00}", with: "")
            storyArray.append(story)
            chapterNumber += 1
            novel.AppendDownloadDate(realm: realm, date: Date())
        }
        RealmStoryBulk.SetStoryArrayWith_new2(realm: realm, novelID: novelID, storyArray: storyArray)
        return true
    }
    

    static func AddNewNovelWithFirstStoryState(state:StoryState) -> (String?, String?, String?)  {
        return RealmUtil.RealmBlock { (realm) -> (String?, String?, String?) in
            let novelID = state.url.absoluteString
            guard novelID.count > 0 else { return (nil, NSLocalizedString("RealmNovel_AddNewNovelWithFirstStoryState_ERROR_InvalidNovelID", comment: "不正なNovelIDが指定されています"), nil) }
            guard let content = state.content, content.count > 0 else { return (nil, NSLocalizedString("RealmNovel_AddNewNovelWithFirstStoryState_ERROR_InvalidContent", comment: "本文の中身がありませんでした"), nil) }
            let prevNovel = SearchNovelWith(realm: realm, novelID: novelID)
            if prevNovel != nil { return (nil, NSLocalizedString("RealmNovel_AddNewNovelWithFirstStoryState_ERROR_NovelAlreadyAlive", comment: "本棚に同じ小説が登録されています(URLが同じ場合はタイトルが変わっても同じ小説と判定されます)") + ": " + (prevNovel?.title ?? "nil"), novelID) }
            let novel = RealmNovel()
            novel.novelID = novelID
            novel.url = novelID
            novel.title = NovelSpeakerUtility.NormalizeNFC((state.title ?? novelID).trimmingCharacters(in: .whitespacesAndNewlines))
            if let writer = state.author {
                novel.writer = NovelSpeakerUtility.NormalizeNFC(writer)
            }
            novel.type = .URL
            novel.m_lastChapterStoryID = RealmStoryBulk.CreateUniqueID(novelID: novelID, chapterNumber: 1)
            var story = Story()
            story.content = content.replacingOccurrences(of: "\u{00}", with: "")
            story.novelID = novel.novelID
            story.chapterNumber = 1
            story.url = novelID
            RealmUtil.WriteWith(realm: realm) { (realm) in
                realm.add(novel, update: .modified)
                RealmStoryBulk.SetStoryWith(realm: realm, story: story)
                for tagName in state.tagArray {
                    RealmNovelTag.AddTag(realm: realm, name: tagName, novelID: novelID, type: "keyword")
                }
            }
            return (novelID, nil, nil)
        }
    }
    
    func AppendDownloadDate(realm:Realm, date:Date) {
        downloadDateArray.append(date)
        while downloadDateArray.count > 10 {
            downloadDateArray.remove(at: 0)
        }
    }
    func AppendDownloadDate(realm:Realm, dateArray:[Date]) {
        var dateArray = Array(downloadDateArray)
        dateArray.append(contentsOf: dateArray)
        while dateArray.count > 10 {
            dateArray.remove(at: 0)
        }
        downloadDateArray.removeAll()
        downloadDateArray.append(objectsIn: dateArray)
    }
    
    func delete(realm:Realm) {
        RealmStoryBulk.RemoveAllStoryWith(realm: realm, novelID: self.novelID)
        if let speechModSettingArray = linkedSpeechModSettingsWith(realm: realm) {
            for speechModSetting in speechModSettingArray {
                speechModSetting.unref(realm:realm, novelID: self.novelID)
            }
        }
        if let speechSectionConfigArray = linkedSpeechSectionConfigsWith(realm: realm) {
            for speechSectionConfig in speechSectionConfigArray {
                speechSectionConfig.unref(realm:realm, novelID: self.novelID)
            }
        }
        if let displaySettingArray = linkedDisplaySettingsWith(realm: realm) {
            for displaySetting in displaySettingArray {
                displaySetting.unref(realm:realm, novelID: self.novelID)
            }
        }
        if let tagArray = linkedTagsWith(realm: realm) {
            for tag in tagArray {
                tag.unref(realm:realm, novelID: self.novelID)
            }
        }
        if let globalState = RealmGlobalState.GetInstanceWith(realm: realm), let index = globalState.novelLikeOrder.index(of: self.novelID) {
            globalState.novelLikeOrder.remove(at: index)
        }
        if let bookmark = RealmBookmark.GetSpeechBookmark(realm: realm, novelID: self.novelID) {
            bookmark.delete(realm: realm)
        }
        ManualDialogueStore.removeNovel(realm: realm, novelID: self.novelID)
        NovelSpeakerUtility.RemoveOuterNovelAttributes(novelID: self.novelID)
        RealmUtil.Delete(realm: realm, model: self)
    }
    
    override var description:String
    {
        get {
            return title
        }
    }
    
    override class func primaryKey() -> String? {
        return "novelID"
    }
    
    override static func indexedProperties() -> [String] {
        return ["writer", "title", "novelID", "isDeleted", "lastDownloadDate", "lastReadDate", "isNotNeedUpdateCheck"]
    }
}
extension RealmNovel: CKRecordConvertible {
}
extension RealmNovel: CKRecordRecoverable {
}
extension RealmNovel: CanWriteIsDeleted {
}
func == (lhs: RealmNovel, rhs: RealmNovel) -> Bool {
    return lhs.novelID == rhs.novelID
}

@objc final class RealmSpeechModSetting : Object {
    @objc dynamic var before : String = "" // primary key
    @objc dynamic var isDeleted: Bool = false
    @objc dynamic var after : String = ""
    @objc dynamic var createdDate = Date()
    @objc dynamic var isUseRegularExpression : Bool = false
    
    static let anyTarget = "novelspeakerdata://any"
    let targetNovelIDArray = List<String>()

    /// この読み替えをどの音声合成エンジンに適用するか(`SpeechEngineType` の rawValue)。
    ///
    /// **空 = 未指定**。これまでのバージョンで作られたデータは全部これになるので、
    /// 空を「どのエンジンにも適用しない」と読んではいけない。
    /// 空の時は従来どおり「標準の読み替え辞書と値が一致すfれば AVSpeechSynthesizer 専用」
    /// という推測に落とす(StoryTextClassifier 参照)。
    /// 利用者が明示的に「全部に適用する」を選んだ場合は `.any` が入る。
    ///
    /// Int で持っているのは、このクラスが `@objc dynamic` の旧記法で書かれていて
    /// `PersistableEnum`(`List<SpeechEngineType>`)を使えないため。
    /// 読み書きは下の `speechEngineTypes` を通す。
    let targetSpeechEngineTypeArray = List<Int>()

    /// 上を `SpeechEngineType` として読み書きする。
    /// 知らない値(新しいバージョンで付いたもの)は読み出し時に落とすが、
    /// 保存されている値自体は消さない。
    var speechEngineTypes: [SpeechEngineType] {
        return targetSpeechEngineTypeArray.compactMap { SpeechEngineType(rawValue: $0) }
    }
    /// Realm の書き込みトランザクションの中から呼ぶ事。
    func setSpeechEngineTypes(_ types: [SpeechEngineType]) {
        targetSpeechEngineTypeArray.removeAll()
        targetSpeechEngineTypeArray.append(objectsIn: types.map { $0.rawValue })
    }

    /// VOICEVOX に渡す読み(カタカナ)。空 = この行では VOICEVOX の辞書を使わない。
    ///
    /// 「読みの修正」は文字列を置換する仕組みなので、読みは変えられても
    /// **アクセントは変えられない**(「橋」「箸」「端」はどれも「ハシ」)。
    /// アクセントまで指定できるのは VOICEVOX 本体のユーザー辞書だけなので、
    /// そこへ登録する内容をここに持つ。
    ///
    /// **カタカナ以外は VOICEVOX が受け付けない。** 読み替え後には漢字や
    /// 引用符での細工が入っている事が普通にあるので、読み替え後をそのまま
    /// 使う事はできず、別に持つ必要がある。
    @objc dynamic var voicevoxPronunciation : String = ""
    /// アクセント核の位置。0 = 平板(下がらない)、N = N モーラ目の後で下がる。
    @objc dynamic var voicevoxAccentType : Int = 0
    /// 優先度(0〜10)。既定は VOICEVOX 側の既定値に合わせて 5。
    ///
    /// Open JTalk は長い語が自動的に勝つ仕組みではないので、
    /// 「黒剣騎士団」と「黒剣」のように登録語同士が食い合う時に要る。
    @objc dynamic var voicevoxWordPriority : Int = VoicevoxUserDictionaryEntry.defaultPriority
    /// VOICEVOX ユーザー辞書の品詞。0 = 固有名詞(従来の既定値)。
    @objc dynamic var voicevoxWordType : Int = VoicevoxUserDictionaryWordType.properNoun.rawValue

    func targetNovelArrayWith(realm:Realm) -> [RealmNovel]? {
        return realm.objects(RealmNovel.self).filter({ (novel) -> Bool in
            return !novel.isDeleted && self.targetNovelIDArray.contains(novel.novelID)
        })
    }
    
    static func GetAllObjectsWith(realm:Realm) -> Results<RealmSpeechModSetting>? {
        return realm.objects(RealmSpeechModSetting.self).filter("isDeleted = false")
    }

    static func SearchFromWith(realm: Realm, beforeString:String) -> RealmSpeechModSetting? {
        if let result = realm.object(ofType: RealmSpeechModSetting.self, forPrimaryKey: beforeString), result.isDeleted == false {
            return result
        }
        return nil
    }

    static func SearchSettingsFor(realm: Realm, novelID:String) -> LazyFilterSequence<Results<RealmSpeechModSetting>>? {
        return realm.objects(RealmSpeechModSetting.self).filter("isDeleted = false").filter({ (setting) -> Bool in
                return setting.targetNovelIDArray.contains(anyTarget) || setting.targetNovelIDArray.contains(novelID)
        })
    }
    
    static func SearchSettingsForContainsAnyNovelID(realm: Realm, novelIDArray:[String]) -> LazyFilterSequence<Results<RealmSpeechModSetting>>? {
        return realm.objects(RealmSpeechModSetting.self).filter("isDeleted = false").filter({ (setting) -> Bool in
            for novelID in novelIDArray {
                if setting.targetNovelIDArray.contains(novelID) {
                    return true
                }
            }
            return false
        })
    }

    func unref(realm:Realm, novelID:String) {
        if let index = targetNovelIDArray.index(of: novelID) {
            targetNovelIDArray.remove(at: index)
            if targetNovelIDArray.count <= 0 {
                delete(realm: realm)
            }
        }
    }
    func delete(realm:Realm) {
        RealmUtil.Delete(realm: realm, model: self)
    }

    override class func primaryKey() -> String? {
        return "before"
    }
    
    override static func indexedProperties() -> [String] {
        return ["before", "after", "createdDate", "isDeleted"]
    }
}
extension RealmSpeechModSetting: CKRecordConvertible {
}
extension RealmSpeechModSetting: CKRecordRecoverable {
}
extension RealmSpeechModSetting: CanWriteIsDeleted {
}

@objc final class RealmSpeechWaitConfig : Object {
    @objc dynamic var targetText : String = "" // primary key
    @objc dynamic var isDeleted: Bool = false
    @objc dynamic var delayTimeInSec : Float = 0.0
    @objc dynamic var createdDate = Date()
    
    static func GetAllObjectsWith(realm: Realm) -> Results<RealmSpeechWaitConfig>? {
        return realm.objects(RealmSpeechWaitConfig.self).filter("isDeleted = false")
    }

    static func SearchFromWith(realm:Realm, targetText:String) -> RealmSpeechWaitConfig? {
        if let result = realm.object(ofType: RealmSpeechWaitConfig.self, forPrimaryKey: targetText), result.isDeleted == false {
            return result
        }
        return nil
    }

    func delete(realm:Realm) {
        RealmUtil.Delete(realm: realm, model: self)
    }
    
    override class func primaryKey() -> String? {
        return "targetText"
    }
    
    override static func indexedProperties() -> [String] {
        return ["targetText", "createdDate", "isDeleted"]
    }
}
extension RealmSpeechWaitConfig: CKRecordConvertible {
}
extension RealmSpeechWaitConfig: CKRecordRecoverable {
}
extension RealmSpeechWaitConfig: CanWriteIsDeleted {
}

/// An additive-field compatibility boundary. IceCream reconstructs missing fields with defaults,
/// so an old record would otherwise erase a display name on realm.add(update: .modified).
/// All normal transport, notification suppression, tokens and deletions remain IceCream's.
final class SpeakerDisplayNameSyncObject: DurablePrivateSyncable {
    private let base: SyncObject<RealmSpeakerSetting,Object,Object,Object>
    init(configuration: Realm.Configuration) {
        base=SyncObject(realmConfiguration:configuration,type:RealmSpeakerSetting.self)
    }
    var recordType: String {base.recordType}
    var zoneID: CKRecordZone.ID {base.zoneID}
    var zoneChangesToken: CKServerChangeToken? {get {base.zoneChangesToken} set {base.zoneChangesToken=newValue}}
    var isCustomZoneCreated: Bool {get {base.isCustomZoneCreated} set {base.isCustomZoneCreated=newValue}}
    var pipeToEngine: (([CKRecord],[CKRecord.ID]) -> Void)? {get {base.pipeToEngine} set {base.pipeToEngine=newValue}}
    func registerLocalDatabase() {base.registerLocalDatabase()}
    func cleanUp() {base.cleanUp()}
    func delete(recordID: CKRecord.ID) {base.delete(recordID:recordID)}
    func applyDeletion(recordID: CKRecord.ID) throws {try base.applyDeletion(recordID:recordID)}
    func resolvePendingRelationships() {base.resolvePendingRelationships()}
    func pushLocalObjectsToCloudKit() {base.pushLocalObjectsToCloudKit()}
    func add(record: CKRecord) {
        do { try apply(record:record) } catch { print("Speaker setting receive failed: \(error)") }
    }
    func apply(record: CKRecord) throws {
        let incoming: CKRecord = try autoreleasepool {
            guard let copy = record.copy() as? CKRecord else {throw CharacterAliasError.stale}
            let realm = try Realm(configuration:base.realmConfiguration)
            realm.refresh()
            let id=copy["name"] as? String ?? copy.recordID.recordName
            // Only an absent field denotes the old format. Explicit values, including an
            // empty string requesting the legacy fallback, remain legitimate remote updates.
            if !copy.allKeys().contains("displayName") {
                if let existing=realm.object(ofType:RealmSpeakerSetting.self,forPrimaryKey:id),!existing.displayName.isEmpty {
                    copy["displayName"]=existing.displayName as CKRecordValue
                }
            }
            if !copy.allKeys().contains("irodoriFallbackVoiceIdentifier") {
                if let existing = realm.object(ofType: RealmSpeakerSetting.self, forPrimaryKey: id) {
                    copy["irodoriFallbackVoiceIdentifier"] = existing.irodoriFallbackVoiceIdentifier as CKRecordValue
                }
            }
            // Older clients/backups omit these additive fields: preserve local edits.
            if let existing=realm.object(ofType:RealmSpeakerSetting.self,forPrimaryKey:id) {
                for key in SpeakerAIProfile.persistedKeys where !copy.allKeys().contains(key) {
                    if let value=existing.value(forKey:key) as? CKRecordValue {copy[key]=value}
                }
            }
            return copy
        }
        incoming["aiGenderImpression"]=SpeakerGenderImpression.normalized(incoming["aiGenderImpression"] as? String ?? "") as CKRecordValue
        try base.apply(record:incoming)
    }
}

@objc final class RealmSpeakerSetting : Object {
    // Legacy names remain immutable IDs. Only newly created settings use UUIDs.
    @objc dynamic var displayName = ""
    @objc dynamic var irodoriFallbackVoiceIdentifier = ""
    @objc dynamic var aiGenderImpression = ""
    @objc dynamic var aiAgeImpression = ""
    @objc dynamic var aiVoiceFeatures = ""
    @objc dynamic var aiOtherFeatures = ""
    @objc dynamic var aiVoiceCandidate = false
    // Only a voice identity acknowledgment, not a second layer of attributes.
    @objc dynamic var aiVoiceBinding = ""

    var displayTitle: String { displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? name : displayName }

    enum NameFailure: LocalizedError {
        case empty, duplicate, missing, standard
        var errorDescription: String? {
            switch self {
            case .empty: return NSLocalizedString("IrodoriL10n_Enter_a_display_name", value: "Enter a display name.", comment: "Irodori and AI interface")
            case .duplicate: return NSLocalizedString("IrodoriL10n_A_speech_setting_with_this_display_name_already_exists", value: "A speech setting with this display name already exists.", comment: "Irodori and AI interface")
            case .missing: return NSLocalizedString("IrodoriL10n_This_speech_setting_was_deleted", value: "This speech setting was deleted.", comment: "Irodori and AI interface")
            case .standard: return NSLocalizedString("IrodoriL10n_The_default_speech_setting_display_name_cannot_be_changed", value: "The default speech setting display name cannot be changed.", comment: "Irodori and AI interface")
            }
        }
    }
    static func checkedDisplayName(_ text: String, realm: Realm, excludingID: String? = nil) throws -> String {
        let title=text.trimmingCharacters(in:.whitespacesAndNewlines).precomposedStringWithCanonicalMapping
        guard !title.isEmpty else {throw NameFailure.empty}
        guard !realm.objects(RealmSpeakerSetting.self).filter("isDeleted = false").contains(where: {
            $0.name != excludingID && $0.displayTitle.precomposedStringWithCanonicalMapping == title
        }) else {throw NameFailure.duplicate}
        return title
    }
    static func newSetting(displayName: String) -> RealmSpeakerSetting {
        let value=RealmSpeakerSetting();value.name=UUID().uuidString;value.aiVoiceCandidate=true
        value.displayName=displayName.trimmingCharacters(in:.whitespacesAndNewlines).precomposedStringWithCanonicalMapping
        return value
    }
    @discardableResult static func create(realm: Realm, displayName: String, inheritingDefaultRate: Bool = false) throws -> RealmSpeakerSetting {
        let title=try checkedDisplayName(displayName,realm:realm)
        let value=newSetting(displayName:title)
        // Explicit creation snapshot only; never put a Realm lookup in persisted field defaults.
        if inheritingDefaultRate,
           let rate = RealmGlobalState.GetInstanceWith(realm: realm)?.defaultSpeakerWith(realm: realm)?.rate,
           rate.isFinite, rate >= AVSpeechUtteranceMinimumSpeechRate, rate <= AVSpeechUtteranceMaximumSpeechRate {
            value.rate = rate
        }
        if realm.isInWriteTransaction {realm.add(value)} else {try realm.write {realm.add(value)}}
        return value
    }
    static func rename(realm: Realm, id: String, displayName: String) throws {
        func update() throws {
            // Recheck inside the write transaction: the default may change while a dialog is open.
            guard RealmGlobalState.GetInstanceWith(realm:realm)?.defaultSpeakerID != id else {throw NameFailure.standard}
            guard let value=SearchFromWith(realm:realm,name:id) else {throw NameFailure.missing}
            value.displayName=try checkedDisplayName(displayName,realm:realm,excludingID:id)
        }
        if realm.isInWriteTransaction {try update()} else {try realm.write {try update()}}
    }
    private func usesUnnamedStandardTitle(standardID: String?) -> Bool {
        name == standardID && displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && UUID(uuidString: name) != nil
    }
    func displayTitle(standardID: String?) -> String {
        if usesUnnamedStandardTitle(standardID: standardID) {
            return NSLocalizedString("CoreDataToRealmTool_DefaultSpeaker", comment: "標準")
        }
        return displayTitle
    }
    func markedDisplayTitle(standardID: String?, forAccessibility: Bool = false) -> String {
        if usesUnnamedStandardTitle(standardID: standardID) { return displayTitle(standardID: standardID) }
        guard name == standardID else { return displayTitle }
        let prefix = forAccessibility
            ? NSLocalizedString("IrodoriL10n_Default_f0da5d", value: "Default, ", comment: "Irodori and AI interface")
            : NSLocalizedString("IrodoriL10n_Default", value: "Default: ", comment: "Irodori and AI interface")
        return prefix + displayTitle
    }
    static func displayPrecedes(_ lhs: RealmSpeakerSetting, _ rhs: RealmSpeakerSetting) -> Bool {
        let result=lhs.displayTitle.compare(rhs.displayTitle,options:[.numeric,.caseInsensitive,.widthInsensitive],locale:Locale(identifier:"ja_JP"))
        return result == .orderedSame ? lhs.name.utf8.lexicographicallyPrecedes(rhs.name.utf8) : result == .orderedAscending
    }
    /// Keep selection values as IDs; disambiguate duplicate labels imported or received from other clients.
    static func selectionLabels(realm: Realm) -> [String:String] {
        let values=realm.objects(RealmSpeakerSetting.self).filter("isDeleted = false").sorted(by:displayPrecedes)
        let standardID=RealmGlobalState.GetInstanceWith(realm:realm)?.defaultSpeakerID
        let grouped=Dictionary(grouping:values,by: { $0.markedDisplayTitle(standardID:standardID) })
        var result:[String:String]=[:],used=Set<String>()
        for value in values {
            var label=value.markedDisplayTitle(standardID:standardID)
            if let peers=grouped[label],peers.count > 1 {
                let duplicateNumber = peers.firstIndex(where: { $0.name == value.name }).map { $0 + 1 } ?? 1
                label += String(format: NSLocalizedString("SpeakerSetting_DuplicateDisplayNameSuffix", comment: "Disambiguates settings sharing a displayed name"), duplicateNumber)
            }
            while used.contains(label) {label += "・"}
            used.insert(label);result[value.name]=label
        }
        return result
    }
    // name が primary key です
    @objc dynamic var name = NSLocalizedString("SpeakerSetting_NewSpeakerSetting", comment: "新規話者設定")
    @objc dynamic var isDeleted: Bool = false
    @objc dynamic var pitch : Float = 1.0
    @objc dynamic var rate : Float = 0.5
    @objc dynamic var lmd : Float = 1.0
    @objc dynamic var acc : Float = 1.0
    @objc dynamic var base : Int32 = 1
    @objc dynamic var volume : Float = 1.0
    @objc dynamic var type : String = "AVSpeechSynthesizer"
    // 注意: ここの既定値は「オブジェクトを1つ作るたび」に評価される。
    // Realm は保存済みのオブジェクトを取り出す時にも Swift の既定値初期化子を走らせるので、
    // 重い処理をそのまま書くと、**1件取り出すごとに**その処理が走る事になる。
    // GuessBestVoiceIdentifier() は中で AVSpeechSynthesisVoice.speechVoices() を呼んでおり、
    // 実機ではこれが100ms級。実測(iPhone・話者設定はたった4件)で
    //   realm.objects(RealmSpeakerSetting.self).filter(...).first
    // 1回に118msかかっており、読み上げ設定の組み立てが1作品0.5秒になる主因だった。
    // (シミュレータでは入っている音声が少なく速いので気付けなかった)
    // GuessBestVoiceIdentifier() 側で結果を覚えるようにして、実質1回だけにしてある。
    @objc dynamic var voiceIdentifier : String = GuessBestVoiceIdentifier()
    @objc dynamic var locale : String = Locale.current.identifier.replacingOccurrences(of: "_", with: "-")
    @objc dynamic var createdDate = Date()
    
    static func GetAllObjectsWith(realm: Realm) -> Results<RealmSpeakerSetting>? {
        return realm.objects(RealmSpeakerSetting.self).filter("isDeleted = false")
    }
    
    /// Cache invalidation also refreshes per-language choices after system voices change.
    static func ClearCachedBestVoiceIdentifier() { SystemVoiceSelection.invalidate() }

    static func GuessBestVoiceIdentifier(language: String? = nil) -> String {
        SystemVoiceSelection.voice(language: language ?? Locale.current.identifier)?.identifier ?? ""
    }

    static func SearchFromWith(realm: Realm, name:String) -> RealmSpeakerSetting? {
        if let result = realm.object(ofType: RealmSpeakerSetting.self, forPrimaryKey: name), result.isDeleted == false {
            return result
        }
        return nil
    }
    
    func delete(realm:Realm) {
        if let sectionConfigArray = RealmSpeechSectionConfig.GetAllObjectsWith(realm: realm)?.filter("speakerID = %@", self.name) {
            for sectionConfig in sectionConfigArray {
                sectionConfig.unref(realm: realm, speakerID: self.name)
            }
        }
        if let novelArray = RealmNovel.GetAllObjectsWith(realm: realm)?.filter("defaultSpeakerID = %@", self.name), let defaultSpeakerID = RealmGlobalState.GetInstanceWith(realm: realm)?.defaultSpeakerWith(realm: realm)?.name {
            for novel in novelArray {
                novel.defaultSpeakerID = defaultSpeakerID
            }
        }
        RealmUtil.Delete(realm: realm, model: self)
    }

    override class func primaryKey() -> String? {
        return "name"
    }
    
    override static func indexedProperties() -> [String] {
        return ["name", "createdDate", "isDeleted"]
    }
}
extension RealmSpeakerSetting: CKRecordConvertible {
}
extension RealmSpeakerSetting: CKRecordRecoverable {
}
extension RealmSpeakerSetting: CanWriteIsDeleted {
}

@objc final class RealmSpeechSectionConfig : Object {
    @objc dynamic var name = "" // primary key
    @objc dynamic var isDeleted: Bool = false
    @objc dynamic var startText = "「"
    @objc dynamic var endText = "」"
    @objc dynamic var createdDate = Date()
    @objc dynamic var speakerID: String = ""
    
    static let anyTarget = "novelspeakerdata://any"
    let targetNovelIDArray = List<String>()
    
    func speakerWith(realm:Realm) -> RealmSpeakerSetting? {
        return realm.objects(RealmSpeakerSetting.self).filter("isDeleted = false AND name = %@", self.speakerID).first
    }
    func targetNovelArrayWith(realm: Realm) -> [RealmNovel]? {
        return realm.objects(RealmNovel.self).filter({ (novel) -> Bool in
            return !novel.isDeleted && self.targetNovelIDArray.contains(novel.novelID)
        })
    }
    // 指定された NovelID に対する default設定以外 の section config をリストにして返します。
    // 複雑なクエリになるので何度も呼び出すような使い方はしないほうが良いです。
    static func SearchSettingsFor(realm: Realm, novelID:String) -> Dictionary<String, RealmSpeechSectionConfig>.Values? {
        var result:[String:RealmSpeechSectionConfig] = [:]
        // anyTarget の物を一旦設定して
        for target in realm.objects(RealmSpeechSectionConfig.self).filter("isDeleted = false").filter({ (setting) -> Bool in
            return setting.targetNovelIDArray.contains(anyTarget)
        }) {
            result[target.startText] = target
        }
        // novelID の物で上書きしたものが目標の設定
        for target in realm.objects(RealmSpeechSectionConfig.self).filter("isDeleted = false").filter({ (setting) -> Bool in
            return setting.targetNovelIDArray.contains(novelID)
        }) {
            result[target.startText] = target
        }
        return result.values
    }

    static func GetAllObjectsWith(realm:Realm) -> Results<RealmSpeechSectionConfig>? {
        return realm.objects(RealmSpeechSectionConfig.self).filter("isDeleted = false")
    }
    
    static func SearchFromWith(realm: Realm, name:String) -> RealmSpeechSectionConfig? {
        if let result = realm.object(ofType: RealmSpeechSectionConfig.self, forPrimaryKey: name), result.isDeleted == false {
            return result
        }
        return nil
    }

    func unref(realm: Realm, novelID: String) {
        if let index = targetNovelIDArray.index(of: novelID) {
            targetNovelIDArray.remove(at: index)
            if targetNovelIDArray.count <= 0 {
                delete(realm: realm)
            }
        }
    }
    func unref(realm: Realm, speakerID: String) {
        if self.speakerID == speakerID {
            delete(realm: realm)
        }
    }
    func delete(realm: Realm) {
        RealmUtil.Delete(realm: realm, model: self)
    }
    
    func AddTargetNovelIDWith(realm: Realm, novelID: String) {
        if novelID.count <= 0 {
            return
        }
        if targetNovelIDArray.contains(novelID) { return }
        RealmUtil.WriteWith(realm: realm) { (realm) in
            self.targetNovelIDArray.append(novelID)
        }
    }
    
    override class func primaryKey() -> String? {
        return "name"
    }
    
    override static func indexedProperties() -> [String] {
        return ["name", "startText", "createdDate", "speakerID", "isDeleted"]
    }
}
extension RealmSpeechSectionConfig: CKRecordConvertible {
}
extension RealmSpeechSectionConfig: CKRecordRecoverable {
}
extension RealmSpeechSectionConfig: CanWriteIsDeleted {
}

enum SpeechViewButtonTypes:String, Codable {
    case audioCacheColors = "audioCacheColors"
    case speechStop = "speechStop"
    case openCurrentWebPage = "openCurrentWebPage"
    case openWebPage = "openWebPage"
    case reload = "reload"
    case share = "share"
    case search = "search"
    case edit = "edit"
    case backup = "backup"
    case detail = "detail"
    case skipBackward = "skipBackward"
    case skipForward = "skipForward"
    case showTableOfContents = "showTableOfContents"
    case searchByText = "searchByText"
    case addPageToOtherNovel = "addPageToOtherNovel"
    case voicevoxCacheGeneration = "voicevoxCacheGeneration"
    case manualDialogue = "manualDialogue"
}

struct SpeechViewButtonSetting: Codable {
    let type:SpeechViewButtonTypes
    var isOn:Bool
    
    static let defaultSetting:[SpeechViewButtonSetting] = [
        SpeechViewButtonSetting(type: .audioCacheColors, isOn: false),
        SpeechViewButtonSetting(type: .addPageToOtherNovel, isOn: false),
        SpeechViewButtonSetting(type: .voicevoxCacheGeneration, isOn: false),
        SpeechViewButtonSetting(type: .manualDialogue, isOn: false),
        SpeechViewButtonSetting(type: .showTableOfContents, isOn: false),
        SpeechViewButtonSetting(type: .skipBackward, isOn: false),
        SpeechViewButtonSetting(type: .skipForward, isOn: false),
        SpeechViewButtonSetting(type: .openCurrentWebPage, isOn: false),
        SpeechViewButtonSetting(type: .openWebPage, isOn: true),
        SpeechViewButtonSetting(type: .reload, isOn: true),
        SpeechViewButtonSetting(type: .share, isOn: true),
        SpeechViewButtonSetting(type: .search, isOn: true),
        SpeechViewButtonSetting(type: .searchByText, isOn: false),
        SpeechViewButtonSetting(type: .backup, isOn: false),
        SpeechViewButtonSetting(type: .detail, isOn: true),
        SpeechViewButtonSetting(type: .edit, isOn: true),
        SpeechViewButtonSetting(type: .speechStop, isOn: true), // ← ⚠️注意: これは一番最後であることを期待されています
    ]
    // 画面下部のボタン群用の既定値。今まで無かった物なので、何も表示しない(全部OFF)。
    static let bottomDefaultSetting:[SpeechViewButtonSetting] = defaultSetting.map({ SpeechViewButtonSetting(type: $0.type, isOn: false) })
    // 画面下部のボタン群用のデコード。
    // 右上用と違い、speechStop の強制表示はしないし、新しい type が増えた時も OFF で足す
    // (勝手に表示が増えないようにするため)。
    static func BottomDataToSettingArray(data:Data) -> [SpeechViewButtonSetting] {
        guard let decoded = try? JSONDecoder().decode([SpeechViewButtonSetting].self, from: data) else { return bottomDefaultSetting }
        var aliveSet = Set<SpeechViewButtonTypes>(defaultSetting.map({ $0.type }))
        var result:[SpeechViewButtonSetting] = []
        for setting in decoded {
            result.append(setting)
            aliveSet.remove(setting.type)
        }
        if aliveSet.remove(.audioCacheColors) != nil { result.insert(SpeechViewButtonSetting(type: .audioCacheColors, isOn: false), at: 0) }
        for setting in bottomDefaultSetting where aliveSet.contains(setting.type) {
            result.append(setting)
        }
        return result
    }
    // 与えられた配列を、defaultSetting に存在するtypeの物を全て含んだ状態にして返します。
    // つまり、壊れていて空の配列になっていれば defaultSetting そのものになるし、
    // 新しい要素が将来的に追加された時に、その要素が含まれないデータを読み込んだ場合でも
    // その新しい要素が追加された状態の配列に修正する、という事をします。
    static func ValidateAndFixSettingArray(settingArray:[SpeechViewButtonSetting]) -> [SpeechViewButtonSetting] {
        var result:[SpeechViewButtonSetting] = []
        var aliveSet:Set<SpeechViewButtonTypes> = Set<SpeechViewButtonTypes>()
        for setting in defaultSetting {
            aliveSet.insert(setting.type)
        }
        for setting in settingArray {
            result.append(setting)
            aliveSet.remove(setting.type)
        }
        if aliveSet.remove(.audioCacheColors) != nil { result.insert(SpeechViewButtonSetting(type: .audioCacheColors, isOn: false), at: 0) }
        for type in aliveSet {
            for setting in defaultSetting {
                if type == setting.type {
                    result.append(setting)
                    break
                }
            }
        }
        return result
    }
    // speechStopボタンが無ければ列の「最後に」追加します
    // (設定タブで並び順を変えられるようになっているので、既にある speechStop の位置は動かさない)
    static func InjectSpeechStopButtonIfNeeded(settingArray:[SpeechViewButtonSetting]) -> [SpeechViewButtonSetting] {
        var result: [SpeechViewButtonSetting] = []
        var speechStopButtonExists:Bool = false
        for setting in settingArray {
            if setting.type == .speechStop {
                speechStopButtonExists = true
            }
            result.append(setting)
        }
        if !speechStopButtonExists {
            let newSetting = SpeechViewButtonSetting(type: .speechStop, isOn: true)
            result.append(newSetting)
        }
        return result
    }
    static func DataToSettingArray(data:Data) -> [SpeechViewButtonSetting] {
        guard let result = try? JSONDecoder().decode([SpeechViewButtonSetting].self, from: data) else { return defaultSetting }
        return InjectSpeechStopButtonIfNeeded(settingArray: ValidateAndFixSettingArray(settingArray: result))
    }
    static func SettingArrayToData(settingArray:[SpeechViewButtonSetting]) -> Data? {
        return try? JSONEncoder().encode(settingArray)
    }
}

enum BookshelfViewButtonTypes:String, Codable {
    case iCloudPull = "iCloudPull"
    case iCloudPush = "iCloudPush"
    case search = "search"
    case edit = "edit"
    case reload = "reaload"
    case order = "order"
    case downloadStatus = "downloadStatus"
    case switchFolder = "switchFolder"
    case stopDownload = "stopDownload"
    case multiSelect = "multiSelect"
}

struct BookshelfViewButtonSetting: Codable {
    let type:BookshelfViewButtonTypes
    var isOn:Bool
    
    static let defaultSetting:[BookshelfViewButtonSetting] = [
        //BookshelfViewButtonSetting(type: .iCloudPull, isOn: false),
        //BookshelfViewButtonSetting(type: .iCloudPush, isOn: false),
        //BookshelfViewButtonSetting(type: .search, isOn: false),
        BookshelfViewButtonSetting(type: .multiSelect, isOn: true),
        BookshelfViewButtonSetting(type: .switchFolder, isOn: true),
        //BookshelfViewButtonSetting(type: .downloadStatus, isOn: false),
        BookshelfViewButtonSetting(type: .order, isOn: true),
        BookshelfViewButtonSetting(type: .stopDownload, isOn: false),
        BookshelfViewButtonSetting(type: .reload, isOn: true),
        BookshelfViewButtonSetting(type: .edit, isOn: true),
    ]
    // 与えられた配列を、defaultSetting に存在するtypeの物を全て含んだ状態にして返します。
    // つまり、壊れていて空の配列になっていれば defaultSetting そのものになるし、
    // 新しい要素が将来的に追加された時に、その要素が含まれないデータを読み込んだ場合でも
    // その新しい要素が追加された状態の配列に修正する、という事をします。
    static func ValidateAndFixSettingArray(settingArray:[BookshelfViewButtonSetting]) -> [BookshelfViewButtonSetting] {
        var result:[BookshelfViewButtonSetting] = []
        var aliveSet:Set<BookshelfViewButtonTypes> = Set<BookshelfViewButtonTypes>()
        for setting in defaultSetting {
            aliveSet.insert(setting.type)
        }
        for setting in settingArray {
            result.append(setting)
            aliveSet.remove(setting.type)
        }
        for type in aliveSet {
            for setting in defaultSetting {
                if type == setting.type {
                    result.append(setting)
                    break
                }
            }
        }
        return result
    }
    static func DataToSettingArray(data:Data) -> [BookshelfViewButtonSetting] {
        guard let result = try? JSONDecoder().decode([BookshelfViewButtonSetting].self, from: data) else { return defaultSetting }
        return ValidateAndFixSettingArray(settingArray: result)
    }
    static func SettingArrayToData(settingArray:[BookshelfViewButtonSetting]) -> Data? {
        return try? JSONEncoder().encode(settingArray)
    }
}
// HTTPCookie を Codable にするのが難しそうだったのでwrapperでごまかします。
// で、HTTPCookie.name とかを参照しても良さそうなのですが、
// アクセサからは全ての情報を参照できなさそうなので
// properties の内容を問答無用で全部保存することにします。(´・ω・`)
class CodableHTTPCookie: Codable {
    class CodableValue: Codable, CustomStringConvertible {
        // HTTPCookie.properties の value には Date と String しか存在しなさそう
        // (HTTPCookieのドキュメントによると "All properties can handle an NSString value, but some can also handle other types." らしいので文字列で指定するのはアリの模様)ですが
        // 意味的には bool 等もあるようなので一応それらも保存できるようにします。
        enum CodableValueType:String, Codable {
            case date
            case string
            case int
            case bool
        }
        let date:Date?
        let string:String?
        let int:Int?
        let bool:Bool?
        let type:CodableValueType
        
        init(date:Date){
            self.date = date
            string = nil
            int = nil
            bool = nil
            type = .date
        }
        init(string:String){
            self.string = string
            date = nil
            int = nil
            bool = nil
            type = .string
        }
        init(int:Int){
            self.int = int
            date = nil
            string = nil
            bool = nil
            type = .int
        }
        init(bool:Bool){
            self.bool = bool
            date = nil
            string = nil
            int = nil
            type = .bool
        }
        func GetValue() -> Any? {
            switch type {
            case .date:
                return date
            case .string:
                return string
            case .int:
                return int
            case .bool:
                return bool
            }
            return nil
        }
        var description:String {
            get {
                switch type {
                case .date:
                    return date?.description ?? "nil(date)"
                case .string:
                    return string ?? "nil(string)"
                case .int:
                    guard let int = int else { return "nil(int)" }
                    return "\(int)"
                case .bool:
                    guard let bool = bool else { return "nil(bool)" }
                    return bool ? "true" : "false"
                }
            }
        }
    }
    
    let properties:[String : CodableValue]
    
    init(from:HTTPCookie) {
        guard let fromProperties = from.properties else { properties = [:]; return }
        var prop:[String:CodableValue] = [:]
        for (key, value) in fromProperties {
            if let date = value as? Date {
                prop[key.rawValue] = CodableValue(date:date)
            }else if let string = value as? String {
                prop[key.rawValue] = CodableValue(string: string)
            }else if let int = value as? Int {
                prop[key.rawValue] = CodableValue(int: int)
            }else if let bool = value as? Bool {
                prop[key.rawValue] = CodableValue(bool: bool)
            }else{
                print("WARNING: HTTPCookie に謎の type が保存されていた: \(key.rawValue): \(String(describing: type(of: value)))")
            }
        }
        properties = prop
    }
    
    var httpCookie: HTTPCookie? {
        get {
            var prop:[HTTPCookiePropertyKey:Any] = [:]
            for (key, value) in properties {
                if let value = value.GetValue() {
                    prop[HTTPCookiePropertyKey(key)] = value
                }
            }
            return HTTPCookie(properties: prop)
        }
    }
    
    
    static func ConvertArrayToCodable(cookieArray:[HTTPCookie]) -> [CodableHTTPCookie] {
        return cookieArray.map({$0.createCodable()})
    }
    static func ConvertArrayFromCodable(cookieArray:[CodableHTTPCookie]) -> ([HTTPCookie], [CodableHTTPCookie]) {
        var result:[HTTPCookie] = []
        var failedResult:[CodableHTTPCookie] = []
        for cookie in cookieArray {
            if let httpCookie = cookie.httpCookie {
                result.append(httpCookie)
            }else{
                failedResult.append(cookie)
            }
        }
        return (result, failedResult)
    }
}

extension HTTPCookie {
    func createCodable() -> CodableHTTPCookie {
        return CodableHTTPCookie(from: self)
    }
}

@objc enum NovelDisplayType: Int {
    case textView = 1
}

/// 本棚の並び替え順
@objc enum NarouContentSortType: Int {
    case NovelUpdatedAt = 0
    case Title = 1
    case Writer = 2
    case Ncode = 3
    case SelfCreatedFolder = 4
    case KeywordTag = 5
    case NovelUpdatedAtWithFolder = 6
    case LastReadDate = 7
    case LikeLevel = 8
    case WebSite = 9
    case CreatedDate = 10
    case PageCount = 11
    // rawValue は RealmGlobalState.bookShelfSortType として永続化されるため、既存の値は変えずに末尾に追加する
    case LastReadDateWithFolder = 12
    case UnreadChapterCount = 13
    case AppleWatchTransferState = 14
}

/// 繰り返し再生の対象タイプ
@objc enum RepeatSpeechType: Int {
    case NoRepeat = 0 // 繰り返し再生はしない
    case RewindToFirstStory = 1 // 全ての章が対象(全ての章を読み終えたら最初の章に戻る)
    case RewindToThisStory = 2 // 一つの章が対象(一つの章を読み終えたらその章の最初に戻る)
    case GoToNextLikeNovel = 3 // 「お気に入り」に登録されている小説のうち、未読の物に切り替えて再生する
    case GoToNextSameFolderdNovel = 4 // 同じ「フォルダ」に登録されている小説のうち、未読のものに切り替えて再生する
    case GoToNextSelectedFolderdNovel = 5 // 指定フォルダの小説のうち未読の物を再生
    case GoToNextSameWriterNovel = 6 // 同じ著者の小説のうち未読の物を再生
    case GoToNextSameWebsiteNovel = 7 // 同じWebサイトの小説のうち未読の物を再生
}

/// 残されるメニュー項目の対象タイプ
///
/// iOS 16 以降は編集メニューが UIMenuElement のツリー(末端は UICommand)として取れるため、
/// EditMenuFilter がこの型のセレクタ名一覧と突き合わせて「残す物以外を全部落とす」形で選別する。
/// iOS 15 では従来通り canPerformAction(_:withSender:) のセレクタ名で判定する。
///
/// 同じメニュー項目でも canPerformAction に飛んでくる名前とメニューツリー中の UICommand の
/// 名前が食い違う物がある(例: canPerformAction は "_share:" だがツリー中は "share:")ため、
/// selectorNames には両方の綴りを列挙してある。
///
/// iOS 18.1 / iOS 26.5 のシミュレータで実測した編集メニューのツリー:
///   com.apple.menu.standard-edit : cut: / copy: / paste: / delete: / select: / selectAll:
///   com.apple.menu.replace       : promptForReplace: / transliterateChinese: / _insertDrawing:
///                                  / showWritingTools: / (com.apple.menu.autofill: captureTextFromCamera:)
///   com.apple.menu.open          : (空)
///   com.apple.menu.format        : (text-style: toggleBoldface: / toggleItalics: / toggleUnderline:)
///                                  (writing-direction: makeTextWritingDirectionRightToLeft:
///                                   / makeTextWritingDirectionLeftToRight:)
///                                  _showTextFormattingOptions:
///   com.apple.menu.lookup        : findSelected: / _define: / _translate:
///   com.apple.menu.learn         : addShortcut:
///   com.apple.command.speech     : _accessibilitySpeak: / _accessibilitySpeakLanguageSelection:
///                                  / _accessibilityPauseSpeaking:
///   com.apple.menu.share         : share:
///   com.apple.menu.dynamic.<UUID>: ことせかい が UIMenuController に積んでいる独自項目
///
/// rawValue は Realm に保存されているので、既存の物(copy/define/translate/addShortcut/share/selectAll)は
/// 絶対に変更しないこと。
enum MenuItemsNotRemovedType: String, CaseIterable {
    // 標準の編集メニュー
    case cut
    case copy // コピー
    case paste
    case deleteText // 削除(delete は紛らわしいので rawValue を deleteText にしてある)
    case select
    case systemSelectAll // OS 標準の「すべてを選択」(ことせかい 独自の selectAll とは別物)
    // 置き換え系
    case promptForReplace // 置き換え...
    case transliterateChinese // 简⇄繁
    case insertDrawing // 描画を挿入
    case writingTools // 作文ツール(iOS 18 で追加された)
    case captureTextFromCamera // テキストをスキャン
    // 書式系
    case bold
    case italic
    case underline
    case writingDirection // 書字方向(右から左/左から右)
    case textFormattingOptions // その他...
    // 調べる系
    case findSelected // 選択部分を検索
    case define // 調べる
    case translate // 翻訳
    // ユーザ辞書
    case addShortcut // ユーザ辞書...
    // 読み上げ系
    case speak // 読み上げ
    case speakLanguageSelection // 読み上げ(言語選択)
    case pauseSpeaking // 読み上げを一時停止
    // 共有
    case share // 共有
    // セレクタを持たない(UIAction で来る)項目。WebView 側で WebKit が足してくる。
    case copyLinkToHighlight // 強調表示部分のリンクをコピー
    // ことせかい 独自項目
    case selectAll // 全てを選択する(ことせかい 独自の selectAllTextWithSender: 項目)

    /// このメニュー項目を表すセレクタ名。
    /// canPerformAction 経由とメニューツリー経由で名前が違う物があるので両方載せている。
    var selectorNames: [String] {
        switch self {
        case .cut: return ["cut:"]
        case .copy: return ["copy:"]
        case .paste: return ["paste:"]
        case .deleteText: return ["delete:"]
        case .select: return ["select:"]
        case .systemSelectAll: return ["selectAll:"]
        case .promptForReplace: return ["promptForReplace:", "_promptForReplace:"]
        case .transliterateChinese: return ["transliterateChinese:", "_transliterateChinese:"]
        case .insertDrawing: return ["_insertDrawing:", "insertDrawing:"]
        case .writingTools: return ["showWritingTools:", "_showWritingTools:"]
        case .captureTextFromCamera: return ["captureTextFromCamera:"]
        case .bold: return ["toggleBoldface:"]
        case .italic: return ["toggleItalics:"]
        case .underline: return ["toggleUnderline:"]
        case .writingDirection: return ["makeTextWritingDirectionRightToLeft:", "makeTextWritingDirectionLeftToRight:"]
        case .textFormattingOptions: return ["_showTextFormattingOptions:", "_showTextStyleOptions:"]
        case .findSelected: return ["findSelected:", "_findSelected:"]
        case .define: return ["_define:", "define:", "_lookup:"]
        case .translate: return ["_translate:", "translate:"]
        case .addShortcut: return ["addShortcut:", "_addShortcut:"]
        // 「読み上げ」には文単位/スペル読みも巻き込んでおく(メニューツリーには出て来ないが
        //  canPerformAction には飛んで来る事があるため)
        case .speak: return ["_accessibilitySpeak:", "_accessibilitySpeakSentence:", "_accessibilitySpeakSpellOut:"]
        case .speakLanguageSelection: return ["_accessibilitySpeakLanguageSelection:"]
        case .pauseSpeaking: return ["_accessibilityPauseSpeaking:"]
        case .share: return ["share:", "_share:"]
        case .selectAll: return ["selectAllTextWithSender:"]
        // UIAction で来る物はセレクタを持たない(actionIdentifiers 側で判別する)
        case .copyLinkToHighlight: return []
        }
    }

    /// セレクタを持たない UIAction を識別するための identifier。
    /// WebView(WKWebView)側では、WebKit が長押しメニューに UIAction を足してくる事がある。
    /// UIAction はハンドラ直結でセレクタが無いため、identifier で判別するしかない。
    var actionIdentifiers: [String] {
        switch self {
        case .copyLinkToHighlight: return ["WKActionScrollToTextFragmentGeneration"]
        default: return []
        }
    }

    /// 設定画面でのグループ分け用のキー。
    /// Eureka の MultipleSelectorViewController はセクションをこのキーの辞書順に並べるので、
    /// メニュー上の並び順を保つために数字にしてある(表示名は sectionTitle(forSectionKey:) で引く)。
    var sectionKey: String {
        switch self {
        case .cut, .copy, .paste, .deleteText, .select, .systemSelectAll: return "1"
        case .promptForReplace, .transliterateChinese, .insertDrawing, .writingTools, .captureTextFromCamera: return "2"
        case .bold, .italic, .underline, .writingDirection, .textFormattingOptions: return "3"
        case .findSelected, .define, .translate: return "4"
        case .addShortcut: return "5"
        case .speak, .speakLanguageSelection, .pauseSpeaking: return "6"
        case .share: return "7"
        // 「コピー」の仲間なので編集グループに入れておく
        case .copyLinkToHighlight: return "1"
        case .selectAll: return "8"
        }
    }
    /// sectionKey に対応する、設定画面に表示するグループ名
    static func sectionTitle(forSectionKey sectionKey: String) -> String? {
        switch sectionKey {
        case "1": return NSLocalizedString("RealmModels_MenuItemsNotRemoved_Section_standardEdit", comment: "編集")
        case "2": return NSLocalizedString("RealmModels_MenuItemsNotRemoved_Section_replace", comment: "置き換え")
        case "3": return NSLocalizedString("RealmModels_MenuItemsNotRemoved_Section_format", comment: "書式")
        case "4": return NSLocalizedString("RealmModels_MenuItemsNotRemoved_Section_lookup", comment: "調べる")
        case "5": return NSLocalizedString("RealmModels_MenuItemsNotRemoved_Section_learn", comment: "ユーザ辞書")
        case "6": return NSLocalizedString("RealmModels_MenuItemsNotRemoved_Section_speech", comment: "読み上げ")
        case "7": return NSLocalizedString("RealmModels_MenuItemsNotRemoved_Section_share", comment: "共有")
        case "8": return NSLocalizedString("RealmModels_MenuItemsNotRemoved_Section_novelSpeaker", comment: "ことせかい")
        default: return nil
        }
    }

    func localizedString() -> String {
        // キーは "RealmModels_MenuItemsNotRemoved_Name_" + rawValue で統一してある。
        // (既存の copy/define/translate/addShortcut/share/selectAll のキーもこの規則に沿っている)
        return NSLocalizedString("RealmModels_MenuItemsNotRemoved_Name_" + rawValue, comment: "長押しメニュー項目名")
    }
    static func convertFromLocalizedString(localizedString: String) -> MenuItemsNotRemovedType? {
        return allCases.first(where: { $0.localizedString() == localizedString })
    }

    func isTargetSelector(selector: Selector) -> Bool {
        return selectorNames.contains(selector.description)
    }
}

enum RepeatSpeechLoopType: String {
    case normal = "Normal"
    case noCheckReadingPoint = "NoCheckReadingPoint"
}

enum LikeButtonDialogType: Int {
    case noDialog = 0 // ダイアログを出さない
    case dialogOnRequested = 1 // ONにするときだけダイアログを出す
    case dialogOffRequested = 2 // OFFにするときだけダイアログを出す
    case dialogAlwaysRequested = 3 // ONでもOFFでもダイアログを出す
}

@objc final class RealmGlobalState: Object {
    static public let UniqueID = "only one object"
    @objc dynamic var id = UniqueID
    @objc dynamic var isDeleted: Bool = false
    @objc dynamic var maxSpeechTimeInSec = 60*60*24-60
    @objc dynamic var isSpeechWaitSettingUseExperimentalWait = false
    let webImportBookmarkArray = List<String>()
    @objc dynamic var readedPrivacyPolicy = ""
    @objc dynamic var isOpenRecentNovelInStartTime = true
    @objc dynamic var isLicenseReaded = false
    @objc dynamic var isDuckOthersEnabled = false
    @objc dynamic var isMixWithOthersEnabled = false
    @objc dynamic var isEscapeAboutSpeechPositionDisplayBugOniOS12Enabled = false
    @objc dynamic var isPlaybackDurationEnabled = false
    @objc dynamic var isShortSkipEnabled = false
    @objc dynamic var isReadingProgressDisplayEnabled = false
    @objc dynamic var isMenuItemIsAddNovelSpeakerItemsOnly = false
    @objc dynamic var isPageTurningSoundEnabled = false
    @objc dynamic var m_bookSelfSortType : Int = Int(NarouContentSortType.Title.rawValue)
    @objc dynamic var IsDisallowsCellularAccess = false
    @objc dynamic var IsNeedConfirmDeleteBook = false
    @objc dynamic var fgColor = Data()
    @objc dynamic var bgColor = Data()
    @objc dynamic var defaultDisplaySettingID = ""
    @objc dynamic var defaultSpeakerID = ""
    @objc dynamic var currentReadingNovelID = ""
    @objc dynamic var currentWebSearchSite = ""
    let autoSplitStringList = List<String>()
    @objc dynamic var novelSpeakerSiteInfoURL = ""
    @objc dynamic var autopagerizeSiteInfoURL = ""
    @objc dynamic var defaultSpeechModURL = ""
    @objc dynamic var searchInfoURL = ""
    @objc dynamic var speechViewButtonSettingArrayData = Data()
    @objc dynamic var cookieArrayData = Data()
    @objc dynamic var m_DisplayType : Int = NovelDisplayType.textView.rawValue
    @objc dynamic var bookshelfViewButtonSettingArrayData = Data()
    @objc dynamic var m_repeatSpeechType : Int = RepeatSpeechType.NoRepeat.rawValue
    @objc dynamic var m_repeatSpeechLoopType : String = RepeatSpeechLoopType.normal.rawValue
    @objc dynamic var isAnnounceAtRepatSpeechTime = true
    @objc dynamic var isOverrideRubyIsEnabled = false
    @objc dynamic var notRubyCharactorStringArray = "・、 　?？!！"
    @objc dynamic var isIgnoreURIStringSpeechEnabled = false
    @objc dynamic var isEnableSwipeOnStoryView = true
    @objc dynamic var isDisableNarouRuby = false
    @objc dynamic var isNeedDisableIdleTimerWhenSpeechTime = false
    @objc dynamic var likeButtonDialogType: Int = LikeButtonDialogType.noDialog.rawValue
    @objc dynamic var isDeleteBlockOnBookshelfTreeView = false
    @objc dynamic var isDynamicNovelDownloadThrottleEnabled = true
    @objc dynamic var baseMaxConcurrentNovelDownloadCount = 5
    // 本文画面で手動スクロールした時に、発話位置への強制スクロール(と強制範囲選択)を
    // 何秒間止めるか。スクロールする度に測り直される。0 でこの機能自体を使わない(常に追従する)。
    @objc dynamic var scrollFollowSuspendSecond = RealmGlobalState.scrollFollowSuspendSecondDefault
    // 小説本文画面の「画面下部」に表示するボタン群の設定。右上のボタン群とは独立している。
    // 今まで無かった物なので、既定は「全部OFF」= 何も表示しない。
    @objc dynamic var speechViewBottomButtonSettingArrayData = Data()
    // 画面下部のボタン群を、章送り(◀ スライダ ▶)のバーに重ねて表示するかどうか。
    // false ならバーの上(本文側)に出すのでバーは押せるが、本文が少し隠れる。
    @objc dynamic var isSpeechViewBottomButtonOverlapsChapterBar = false
    let novelLikeOrder = List<String>()
    let menuItemsNotRemoved = List<String>()
    let preferredSiteInfoURLList = List<String>()
    
    // scrollFollowSuspendSecond に設定できる最大値(設定画面のスライダ上限と、復元時の丸めに使う)
    static let scrollFollowSuspendSecondMax = 60
    // scrollFollowSuspendSecond の既定値。
    // 今までは常に自動スクロールしていたので、いきなり長く止まると
    // 「誤タップで動かなくなった」と受け取られかねない。まずは短くしておいて、
    // 頻繁に先読みしたい人には設定で伸ばしてもらう。
    static let scrollFollowSuspendSecondDefault = 5

    static let isForceSiteInfoReloadIsEnabledKey = "NovelSpeaker_IsForceSiteInfoReloadIsEnabled"
    static func GetIsForceSiteInfoReloadIsEnabled() -> Bool {
        let userDefaults = UserDefaults.standard
        userDefaults.register(defaults: [RealmGlobalState.isForceSiteInfoReloadIsEnabledKey : false])
        return userDefaults.bool(forKey: RealmGlobalState.isForceSiteInfoReloadIsEnabledKey)
    }
    static func SetIsForceSiteInfoReloadIsEnabled(newValue:Bool) {
        let userDefaults = UserDefaults.standard
        userDefaults.set(newValue, forKey: RealmGlobalState.isForceSiteInfoReloadIsEnabledKey)
    }
    
    var bookShelfSortType : NarouContentSortType {
        get {
            return NarouContentSortType(rawValue: Int(m_bookSelfSortType)) ?? NarouContentSortType.Title
        }
        set {
            m_bookSelfSortType = Int(newValue.rawValue)
        }
    }
    // 表示形式用(将来的に縦書きにするとかWebページそのものを表示するとかそういうのに対応しようって奴)
    var novelDisplayType : NovelDisplayType {
        get {
            return NovelDisplayType(rawValue: self.m_DisplayType) ?? NovelDisplayType.textView
        }
        set {
            self.m_DisplayType = newValue.rawValue
        }
    }
    var repeatSpeechType : RepeatSpeechType {
        get {
            return RepeatSpeechType(rawValue: Int(m_repeatSpeechType)) ?? RepeatSpeechType.NoRepeat
        }
        set {
            m_repeatSpeechType = Int(newValue.rawValue)
        }
    }
    var repeatSpeechLoopType : RepeatSpeechLoopType {
        get {
            return RepeatSpeechLoopType(rawValue: m_repeatSpeechLoopType) ?? RepeatSpeechLoopType.normal
        }
        set {
            m_repeatSpeechLoopType = newValue.rawValue
        }
    }
    func defaultDisplaySettingWith(realm:Realm) -> RealmDisplaySetting? {
        return realm.objects(RealmDisplaySetting.self).filter("isDeleted = false AND name = %@", self.defaultDisplaySettingID).first
    }
    func defaultSpeakerWith(realm: Realm) -> RealmSpeakerSetting? {
        return realm.objects(RealmSpeakerSetting.self).filter("isDeleted = false AND name = %@", self.defaultSpeakerID).first
    }
    func calcLikeLevel(novelID:String) -> Int {
        guard let index = novelLikeOrder.index(of: novelID) else { return 0 }
        return novelLikeOrder.count - index
    }
    // background fetch の設定は その端末 だけに依存するようにしないとおかしなことになるので、UserDefaults.standard を使います
    static let isBackgroundNovelFetchEnabledKey = "NovelSpeaker_RealmModels_IsBackgroundNovelFetchEnabled"
    var isBackgroundNovelFetchEnabled : Bool {
        get {
            let userDefaults = UserDefaults.standard
            userDefaults.register(defaults: [RealmGlobalState.isBackgroundNovelFetchEnabledKey : false])
            return userDefaults.bool(forKey: RealmGlobalState.isBackgroundNovelFetchEnabledKey)
        }
        set {
            let userDefaults = UserDefaults.standard
            userDefaults.set(newValue, forKey: RealmGlobalState.isBackgroundNovelFetchEnabledKey)
        }
    }
    var backgroundColor:UIColor? {
        get {
            if let color = try? JSONSerialization.jsonObject(with: bgColor, options: .allowFragments) as? NSDictionary, let red = color.object(forKey: "red") as? NSNumber, let green = color.object(forKey: "green") as? NSNumber, let blue = color.object(forKey: "blue") as? NSNumber, let alpha = color.object(forKey: "alpha") as? NSNumber {
                return UIColor(red: CGFloat(red.floatValue), green: CGFloat(green.floatValue), blue: CGFloat(blue.floatValue), alpha: CGFloat(alpha.floatValue))
            }
            #if !os(watchOS)
            if #available(iOS 13.0, *) {
                return UIColor.systemBackground
            }
            #endif
            return UIColor.white
        }
        set(color) {
            var red:CGFloat = -1.0
            var green:CGFloat = -1.0
            var blue:CGFloat = -1.0
            var alpha:CGFloat = -1.0
            guard let color = color else {
                bgColor = Data()
                return
            }
            if color.getRed(&red, green: &green, blue: &blue, alpha: &alpha) {
                var colorSetting = Dictionary<String,Float>()
                colorSetting["red"] = Float(red)
                colorSetting["green"] = Float(green)
                colorSetting["blue"] = Float(blue)
                colorSetting["alpha"] = Float(alpha)
                if let jsonData = try? JSONSerialization.data(withJSONObject: colorSetting, options: []) {
                    bgColor = jsonData
                }
            }
        }
    }
    var foregroundColor:UIColor? {
        get {
            if let color = try? JSONSerialization.jsonObject(with: fgColor, options: .allowFragments) as? NSDictionary, let red = color.object(forKey: "red") as? NSNumber, let green = color.object(forKey: "green") as? NSNumber, let blue = color.object(forKey: "blue") as? NSNumber, let alpha = color.object(forKey: "alpha") as? NSNumber {
                return UIColor(red: CGFloat(red.floatValue), green: CGFloat(green.floatValue), blue: CGFloat(blue.floatValue), alpha: CGFloat(alpha.floatValue))
            }
            #if !os(watchOS)
            if #available(iOS 13.0, *) {
                return UIColor.label
            }
            #endif
            return UIColor.black
        }
        set(color) {
            var red:CGFloat = -1.0
            var green:CGFloat = -1.0
            var blue:CGFloat = -1.0
            var alpha:CGFloat = -1.0
            guard let color = color else {
                fgColor = Data()
                return
            }
            if color.getRed(&red, green: &green, blue: &blue, alpha: &alpha) {
                var colorSetting = Dictionary<String,Float>()
                colorSetting["red"] = Float(red)
                colorSetting["green"] = Float(green)
                colorSetting["blue"] = Float(blue)
                colorSetting["alpha"] = Float(alpha)
                if let jsonData = try? JSONSerialization.data(withJSONObject: colorSetting, options: []) {
                    fgColor = jsonData
                }
            }
        }
    }
    static func GetLastReadStory(realm: Realm) -> Story? {
        return GetLastReadNovel(realm: realm)?.readingChapterWith(realm: realm)
    }
    static func GetLastReadNovel(realm: Realm) -> RealmNovel? {
        guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm) else { return nil }
        return RealmNovel.SearchNovelWith(realm: realm, novelID: globalState.currentReadingNovelID)
    }
    
    static public func GetInstanceWith(realm:Realm) -> RealmGlobalState? {
        guard let obj = realm.object(ofType: RealmGlobalState.self, forPrimaryKey: UniqueID) else { return nil }
        if obj.isDeleted { return nil }
        return obj
    }

    func GetSpeechViewButtonSetting() -> [SpeechViewButtonSetting] {
        return SpeechViewButtonSetting.DataToSettingArray(data: self.speechViewButtonSettingArrayData)
    }
    func SetSpeechViewButtonSettingWith(realm:Realm, newValue:[SpeechViewButtonSetting]) {
        self.speechViewButtonSettingArrayData = SpeechViewButtonSetting.SettingArrayToData(settingArray: newValue) ?? Data()
    }
    
    func GetSpeechViewBottomButtonSetting() -> [SpeechViewButtonSetting] {
        return SpeechViewButtonSetting.BottomDataToSettingArray(data: self.speechViewBottomButtonSettingArrayData)
    }
    func SetSpeechViewBottomButtonSettingWith(realm:Realm, newValue:[SpeechViewButtonSetting]) {
        self.speechViewBottomButtonSettingArrayData = SpeechViewButtonSetting.SettingArrayToData(settingArray: newValue) ?? Data()
    }

    func GetBookshelfViewButtonSetting() -> [BookshelfViewButtonSetting] {
        return BookshelfViewButtonSetting.DataToSettingArray(data: self.bookshelfViewButtonSettingArrayData)
    }
    func SetBookshelfViewButtonSettingWith(realm:Realm, newValue:[BookshelfViewButtonSetting]) {
        self.bookshelfViewButtonSettingArrayData = BookshelfViewButtonSetting.SettingArrayToData(settingArray: newValue) ?? Data()
    }
    
    @discardableResult
    func MergeCookieArrayWith(realm:Realm, cookieArray:[HTTPCookie]) -> Bool {
        let currentCookieArray = GetCookieArray() ?? []
        let filterdCookieArray = NiftyUtility.RemoveExpiredCookie(cookieArray: NiftyUtility.MergeCookieArray(currentCookieArray: currentCookieArray, newCookieArray: cookieArray))
        let codableArray = CodableHTTPCookie.ConvertArrayToCodable(cookieArray: filterdCookieArray)
        guard let cookieData = try? JSONEncoder().encode(codableArray) else { return false }
        self.cookieArrayData = cookieData
        return true
    }
    
    func GetCookieArray() -> [HTTPCookie]? {
        guard let codableArray = try? JSONDecoder().decode([CodableHTTPCookie].self, from: self.cookieArrayData) else { return nil }
        return NiftyUtility.RemoveExpiredCookie(cookieArray: CodableHTTPCookie.ConvertArrayFromCodable(cookieArray: codableArray).0)
    }

    override class func primaryKey() -> String? {
        return "id"
    }
}
extension RealmGlobalState: CKRecordConvertible {
}
extension RealmGlobalState: CKRecordRecoverable {
}
extension RealmGlobalState: CanWriteIsDeleted {
}

@objc final class RealmDisplaySetting: Object {
    @objc dynamic var name : String = "" // primary key
    @objc dynamic var isDeleted: Bool = false
    @objc dynamic var textSizeValue: Float = 58.0
    @objc dynamic var lineSpacing: Float = 3.0
    @objc dynamic var fontID = ""
    @objc dynamic var m_ViewType: String = ViewType.normal.rawValue
    @objc dynamic var createdDate = Date()
    
    let targetNovelIDArray = List<String>()
    
    enum ViewType: String, CaseIterable {
        case normal = "Normal"
        case webViewVertical = "WebViewVertical"
        case webViewHorizontal = "WebViewHorizontal"
        case webViewVertical2Column = "WebViewVertical2Column"
        case webViewOriginal = "WebViewOriginal"
    }

    func targetNovelArrayWith(realm:Realm) -> [RealmNovel]? {
        return realm.objects(RealmNovel.self).filter({ (novel) -> Bool in
            return !novel.isDeleted && self.targetNovelIDArray.contains(novel.novelID)
        })
    }
    
    static func GetAllObjectsWith(realm:Realm) -> Results<RealmDisplaySetting>? {
        return realm.objects(RealmDisplaySetting.self).filter("isDeleted = false")
    }

    static func SearchFromWith(realm: Realm, name:String) -> RealmDisplaySetting? {
        if let result = realm.object(ofType: RealmDisplaySetting.self, forPrimaryKey: name), result.isDeleted == false {
            return result
        }
        return nil
    }
    
    static func convertFontSizeValue(textSizeValue:Float) -> Float {
        var value = textSizeValue
        if value < 1.0 {
            value = 50.0;
        }else if value > 100.0 {
            value = 100.0;
        }
        let num = pow(1.05, value) + 1.0;
        return num;
    }

    var font : UIFont {
        get {
            let fontSize = RealmDisplaySetting.convertFontSizeValue(textSizeValue: self.textSizeValue)
            let fontName = self.fontID
            if fontName.count > 0, let font = UIFont(name: fontName, size: CGFloat(fontSize)) {
                return font
            }
            return UIFont.systemFont(ofSize: CGFloat(fontSize))
        }
    }

    // value は 1 から 100 までを変化していて、実際に開く行間の値(pixel数？)を返す。
    // 計算としては基本が 1.05^value の曲線(最初なだらかで最後急激に上がる奴)で、value が 100 の時には 500 になるような値とします。
    // NSAttributeString の lineSpacing は、フォントサイズを含んだ値になるようなので、
    // 「行間」という単語からするとよくわからん動きになるけれどまぁいいかとします。
    static func convertLineSpacingValueFrom(lineSpacing:Float) -> CGFloat {
        var value = Float(lineSpacing)
        if value < 0.0 {
            value = 0.0;
        }else if value > 100.0 {
            value = 100.0;
        }
        return CGFloat(pow(1.05, value) * 499 / pow(1.05, 99) + 1.0)
    }
    var lineSpacingDisplayValue: CGFloat {
        get {
            return RealmDisplaySetting.convertLineSpacingValueFrom(lineSpacing: self.lineSpacing)
        }
    }
    
    var viewType:ViewType {
        get {
            guard let viewType = ViewType(rawValue: m_ViewType) else { return ViewType.normal }
            return viewType
        }
        set {
            m_ViewType = newValue.rawValue
        }
    }

    func unref(realm: Realm, novelID: String) {
        if let index = targetNovelIDArray.index(of: novelID) {
            targetNovelIDArray.remove(at: index)
            if targetNovelIDArray.count <= 0 {
                delete(realm: realm)
            }
        }
    }
    func delete(realm:Realm) {
        RealmUtil.Delete(realm: realm, model: self)
    }
    
    override class func primaryKey() -> String? {
        return "name"
    }
    override static func indexedProperties() -> [String] {
        return ["name", "createdDate", "isDeleted"]
    }
}
extension RealmDisplaySetting:CKRecordConvertible{
}
extension RealmDisplaySetting:CKRecordRecoverable{
}
extension RealmDisplaySetting: CanWriteIsDeleted {
}

@objc final class RealmNovelTag: Object {
    // type+name を primaryKey にします。
    @objc dynamic var id: String = ""
    @objc dynamic var type : String = ""
    @objc dynamic var name : String = ""
    @objc dynamic var isDeleted: Bool = false
    @objc dynamic var hint : String = ""
    @objc dynamic var createdDate = Date()
    
    let targetNovelIDArray = List<String>()
    
    struct TagType {
        static let Keyword = "keyword"
        static let Folder = "folder"
    }
    
    func targetNovelArrayWith(realm:Realm) -> [RealmNovel]? {
        let novels = realm.objects(RealmNovel.self)
        var novelID2NovelMap = [String:RealmNovel]()
        for novel in novels {
            novelID2NovelMap[novel.novelID] = novel
        }
        return targetNovelArrayFrom(novelID2NovelMap: novelID2NovelMap)
    }
    
    func targetNovelArrayFrom(novelID2NovelMap:[String:RealmNovel]) -> [RealmNovel]? {
        var result = [RealmNovel]()
        for novelID in self.targetNovelIDArray {
            if let novel = novelID2NovelMap[novelID] {
                result.append(novel)
            }
        }
        if result.count <= 0 { return nil }
        return result
    }
    
    static func CreateNewTag(name:String, type:String) -> RealmNovelTag {
        let tag = RealmNovelTag()
        tag.id = CreateUniqueID(name: name, type: type)
        tag.name = name
        tag.type = type
        return tag
    }
    
    static func GetAllObjectsWith(realm: Realm) -> Results<RealmNovelTag>? {
        return RealmUtil.RealmBlock {
            return $0.objects(RealmNovelTag.self).filter("isDeleted = false")
        }
    }
    static func GetObjectsFor(realm: Realm, type:String) -> Results<RealmNovelTag>? {
        return GetAllObjectsWith(realm: realm)?.filter("type = %@", type)
    }
    
    static func SearchWith(realm: Realm, name:String, type:String) -> RealmNovelTag? {
        guard let obj = realm.object(ofType: RealmNovelTag.self, forPrimaryKey: RealmNovelTag.CreateUniqueID(name: name, type: type)) else { return nil }
        if obj.isDeleted { return nil }
        return obj
    }

    static func SearchWith(realm: Realm, novelID:String, type:String) -> LazyFilterSequence<Results<RealmNovelTag>>? {
        return realm.objects(RealmNovelTag.self).filter("isDeleted = false AND type = %@", type).filter({ (tag) -> Bool in
            return tag.targetNovelIDArray.contains(novelID)
        })
    }
    
    // RealmWrite の中で呼んでください
    static func AddTag(realm: Realm, name:String, novelID: String, type: String) {
        let tagName = NovelSpeakerUtility.CleanTagString(tag: name)
        if tagName.count <= 0 || novelID.count <= 0 {
            return
        }
        if let tag = SearchWith(realm: realm, name: tagName, type: type) {
            if !tag.targetNovelIDArray.contains(novelID) {
                tag.targetNovelIDArray.append(novelID)
            }
        }else{
            let tag = CreateNewTag(name: tagName, type: type)
            tag.targetNovelIDArray.append(novelID)
            realm.add(tag, update: .modified)
        }
    }
    static func AddTag(realm: Realm, name:String, novelIDArray: [String], type: String) {
        guard let novelArray = RealmNovel.SearchNovelWith(realm: realm, novelIDArray: novelIDArray) else { return }
        let cleanNovelIDArray = Array(novelArray.map({$0.novelID}))
        let tagName = NovelSpeakerUtility.CleanTagString(tag: name)
        if tagName.count <= 0 || cleanNovelIDArray.count <= 0 {
            return
        }
        if let tag = SearchWith(realm: realm, name: tagName, type: type) {
            for novelID in cleanNovelIDArray {
                if !tag.targetNovelIDArray.contains(novelID) {
                    tag.targetNovelIDArray.append(novelID)
                }
            }
            realm.add(tag, update: .modified)
        } else {
            let tag = CreateNewTag(name: tagName, type: type)
            tag.targetNovelIDArray.append(objectsIn: cleanNovelIDArray)
            realm.add(tag, update: .modified)
        }
    }
    static func OverrideTagLinkedNovelIDArray(realm: Realm, name:String, novelIDArray: [String], type: String) {
        guard let novelArray = RealmNovel.SearchNovelWith(realm: realm, novelIDArray: novelIDArray) else { return }
        let cleanNovelIDArray = Array(novelArray.map({$0.novelID}))
        let tagName = NovelSpeakerUtility.CleanTagString(tag: name)
        if tagName.count <= 0 || cleanNovelIDArray.count <= 0 || cleanNovelIDArray.count != novelIDArray.count {
            return
        }
        if let tag = SearchWith(realm: realm, name: tagName, type: type) {
            tag.targetNovelIDArray.removeAll()
            tag.targetNovelIDArray.append(objectsIn: novelIDArray)
            realm.add(tag, update: .modified)
        } else {
            let tag = CreateNewTag(name: tagName, type: type)
            tag.targetNovelIDArray.append(objectsIn: novelIDArray)
            realm.add(tag, update: .modified)
        }
    }
    
    static func CreateUniqueID(name:String, type:String) -> String {
        return "\(type)\n\(name)"
    }
    static func TagIDToName(tagID:String) -> String {
        if let colonIndex = tagID.firstIndex(of: "\n") {
            let index = tagID.index(colonIndex, offsetBy: 1)
            return String(tagID[index...])
        }
        return ""
    }
    static func TagIDToType(tagID:String) -> String {
        if let index = tagID.firstIndex(of: "\n") {
            return String(tagID[..<index])
        }
        return ""
    }
    
    static func UnrefFor(realm:Realm, name:String, type:String, novelIDArray:[String]) {
        guard let tag = SearchWith(realm: realm, name: name, type: type) else { return }
        let newValue = Array(tag.targetNovelIDArray.filter({!novelIDArray.contains($0)}))
        tag.targetNovelIDArray.removeAll()
        tag.targetNovelIDArray.append(objectsIn: newValue)
    }
    
    func unref(realm:Realm, novelID:String) {
        if let index = targetNovelIDArray.index(of: novelID) {
            targetNovelIDArray.remove(at: index)
            if targetNovelIDArray.count <= 0 {
                delete(realm: realm)
            }
        }
    }
    func delete(realm:Realm) {
        RealmUtil.Delete(realm: realm, model: self)
    }
    
    override class func primaryKey() -> String? {
        return "id"
    }
    
    override static func indexedProperties() -> [String] {
        return ["id", "name", "type", "createdDate", "isDeleted", "hint"]
    }
}
extension RealmNovelTag: CKRecordConvertible {
}
extension RealmNovelTag: CKRecordRecoverable {
}
extension RealmNovelTag: CanWriteIsDeleted {
}

@objc final class RealmBookmark: Object {
    @objc dynamic var id = "" // primary key
    @objc dynamic var isDeleted: Bool = false
    @objc dynamic var createdDate = Date()
    @objc dynamic var novelID:String = ""
    @objc dynamic var chapterNumber:Int = 0
    @objc dynamic var location:Int = 0
    
    enum BookmarkType:String {
        case novelSpeechLocation = "novelSpeechLocation"
        case userBookmark = "userBookmark"
    }
    
    static func CreateUniqueID(type:BookmarkType, hint:String) -> String {
        return "\(type.rawValue):\(hint)"
    }
    static func UniqueIDToHint(uniqueID:String) -> String {
        if let colonIndex = uniqueID.firstIndex(of: ":") {
            let index = uniqueID.index(colonIndex, offsetBy: 1)
            return String(uniqueID[index...])
        }
        return ""
    }
    static func UniqueIDToType(uniqueID:String) -> BookmarkType? {
        if let index = uniqueID.firstIndex(of: ":") {
            switch String(uniqueID[..<index]) {
            case BookmarkType.novelSpeechLocation.rawValue:
                return BookmarkType.novelSpeechLocation
            case BookmarkType.userBookmark.rawValue:
                return BookmarkType.userBookmark
            default:
                return nil
            }
        }
        return nil
    }

    static func SetBookmarkWith(realm: Realm, type:BookmarkType, hint:String, novelID:String, chapterNumber:Int, location:Int){
        if let obj = SearchObjectFromWith(realm: realm, type: type, hint: hint) {
            if obj.novelID == novelID, obj.chapterNumber == chapterNumber, obj.location == location { return }
            RealmUtil.WriteWith(realm: realm) { (realm) in
                obj.novelID = novelID
                obj.chapterNumber = chapterNumber
                obj.location = location
                realm.add(obj, update: .modified)
            }
            return
        }
        RealmUtil.WriteWith(realm: realm) { (realm) in
            let obj = RealmBookmark()
            obj.id = CreateUniqueID(type: type, hint: hint)
            obj.novelID = novelID
            obj.chapterNumber = chapterNumber
            obj.location = location
            realm.add(obj, update: .modified)
        }
    }
    
    static func SetSpeechBookmarkWith(realm: Realm, novelID: String, chapterNumber:Int, location: Int) {
        SetBookmarkWith(realm: realm, type: .novelSpeechLocation, hint: novelID, novelID: novelID, chapterNumber: chapterNumber, location: location)
    }
    
    static func GetSpeechBookmark(realm: Realm, novelID: String) -> RealmBookmark? {
        return SearchObjectFromWith(realm: realm, type: .novelSpeechLocation, hint: novelID)
    }

    static func SearchObjectFromWith(realm: Realm, type:BookmarkType, hint:String) -> RealmBookmark? {
        return realm.object(ofType: RealmBookmark.self, forPrimaryKey: CreateUniqueID(type: type, hint: hint))
    }
    
    static func GetAllObjectsWith(realm: Realm) -> Results<RealmBookmark>? {
        return realm.objects(RealmBookmark.self).filter("isDeleted = false")
    }
    
    func delete(realm:Realm) {
        RealmUtil.Delete(realm: realm, model: self)
    }
    
    override class func primaryKey() -> String? {
        return "id"
    }

    override static func indexedProperties() -> [String] {
        return ["id", "storyID"]
    }
}
extension RealmBookmark: CKRecordConvertible {
}
extension RealmBookmark: CKRecordRecoverable {
}
extension RealmBookmark: CanWriteIsDeleted {
}

@objc final class RealmNovelImportSetting: Object, ObjectKeyIdentifiable {
    enum ScopeType: Int {
        case site = 0
        case novel = 1
    }

    @objc dynamic var id = "" // primary key. "site:<siteInfoId>" または "novel:<siteInfoId>:<novelID>"
    @objc dynamic var m_scopeType = ScopeType.site.rawValue
    @objc dynamic var siteInfoId = ""
    @objc dynamic var novelID = ""
    @objc dynamic var isDeleted: Bool = false
    @objc dynamic var createdDate = Date()
    // targets は互換性のため名前を維持しています。意味としては「有効にする pageElementDict の ID」です。
    let targets = List<String>()
    // ユーザが最後に設定を確認/保存した時点で存在していた pageElementDict の ID です。
    let seenTargets = List<String>()

    var scopeType: ScopeType {
        get {
            return ScopeType(rawValue: m_scopeType) ?? .site
        }
        set {
            m_scopeType = newValue.rawValue
        }
    }

    static func CreateUniqueID(scopeType: ScopeType, siteInfoId: String, novelID: String?) -> String {
        switch scopeType {
        case .site:
            return "site:\(siteInfoId)"
        case .novel:
            return "novel:\(siteInfoId):\(novelID ?? "")"
        }
    }
    
    static func GetNovelImportSetting(realm: Realm, siteInfoId: String) -> RealmNovelImportSetting? {
        return GetNovelImportSetting(realm: realm, scopeType: .site, siteInfoId: siteInfoId, novelID: nil)
    }

    static func GetNovelImportSetting(realm: Realm, scopeType: ScopeType, siteInfoId: String, novelID: String?) -> RealmNovelImportSetting? {
        let id = CreateUniqueID(scopeType: scopeType, siteInfoId: siteInfoId, novelID: novelID)
        return realm.object(ofType: RealmNovelImportSetting.self, forPrimaryKey: id)
    }

    static func Create(scopeType: ScopeType, siteInfoId: String, novelID: String?) -> RealmNovelImportSetting {
        let setting = RealmNovelImportSetting()
        setting.scopeType = scopeType
        setting.siteInfoId = siteInfoId
        setting.novelID = novelID ?? ""
        setting.id = CreateUniqueID(scopeType: scopeType, siteInfoId: siteInfoId, novelID: novelID)
        return setting
    }

    static func GetAllObjectsWith(realm: Realm) -> Results<RealmNovelImportSetting>? {
        return realm.objects(RealmNovelImportSetting.self).filter("isDeleted = false")
    }
    
    func delete(realm:Realm) {
        RealmUtil.Delete(realm: realm, model: self)
    }
    
    override class func primaryKey() -> String? {
        return "id"
    }

    override static func indexedProperties() -> [String] {
        return ["id"]
    }
}
extension RealmNovelImportSetting: CKRecordConvertible {
}
extension RealmNovelImportSetting: CKRecordRecoverable {
}
extension RealmNovelImportSetting: CanWriteIsDeleted {
}

// Manual assignment metadata is separate from downloaded Story bulk assets.
@objc final class RealmManualDialoguePerson: Object {
    @objc dynamic var id = UUID().uuidString
    @objc dynamic var novelID = ""
    @objc dynamic var name = ""
    let aliases = List<String>()

    func replaceAliases(_ values: [String]) {
        aliases.removeAll(); aliases.append(objectsIn: values)
    }

    // JSON remains only a compatibility projection, not a Realm property.
    var aliasesJSON: String {
        get { (try? CharacterAliases.encode(Array(aliases), canonical: name)) ?? "[]" }
        set {
            guard let values = try? CharacterAliases.decode(newValue, canonical: name) else { return }
            replaceAliases(values)
        }
    }
    @objc dynamic var avatarStyleJSON = ""
    @objc dynamic var speakerID = ""
    // Empty is the existing/manual state. Pending and rejected are local
    // AI states, never represented as physical deletion while under review.
    @objc dynamic var aiReviewState = ""
    @objc dynamic var aiReviewOrigin = ""
    @objc dynamic var updatedDate = Date()
    @objc dynamic var isDeleted = false
    override class func primaryKey() -> String? { "id" }
    override static func indexedProperties() -> [String] { ["novelID", "isDeleted", "speakerID"] }
}
extension RealmManualDialoguePerson: CKRecordConvertible {
    var record:CKRecord {
        let result=CKRecord(recordType:Self.recordType,recordID:recordID)
        for key in ["id", "novelID", "name", "avatarStyleJSON", "speakerID", "updatedDate", "isDeleted"] {result[key]=self[key] as? CKRecordValue}
        result["aliasesJSON"] = aliasesJSON as CKRecordValue
        result["aiReviewOrigin"] = ManualDialogueAIReview.checkedPersonOrigin(aiReviewOrigin,person:self) as CKRecordValue
        return result
    }
}
extension RealmManualDialoguePerson: CKRecordRecoverable {}
extension RealmManualDialoguePerson: CanWriteIsDeleted {}

// Map the existing wire string into the canonical list before durable IceCream apply.
final class ManualDialoguePersonSyncObject: DurablePrivateSyncable {
    private let base: SyncObject<RealmManualDialoguePerson,Object,Object,Object>
    init(configuration: Realm.Configuration) {
        base=SyncObject(realmConfiguration:configuration,type:RealmManualDialoguePerson.self)
    }
    var recordType: String {base.recordType}
    var zoneID: CKRecordZone.ID {base.zoneID}
    var zoneChangesToken: CKServerChangeToken? {get {base.zoneChangesToken} set {base.zoneChangesToken=newValue}}
    var isCustomZoneCreated: Bool {get {base.isCustomZoneCreated} set {base.isCustomZoneCreated=newValue}}
    var pipeToEngine: (([CKRecord],[CKRecord.ID]) -> Void)? {get {base.pipeToEngine} set {base.pipeToEngine=newValue}}
    func registerLocalDatabase() {base.registerLocalDatabase()}
    func cleanUp() {base.cleanUp()}
    func delete(recordID: CKRecord.ID) {base.delete(recordID:recordID)}
    func applyDeletion(recordID: CKRecord.ID) throws {try base.applyDeletion(recordID:recordID)}
    func resolvePendingRelationships() {base.resolvePendingRelationships()}
    func pushLocalObjectsToCloudKit() {base.pushLocalObjectsToCloudKit()}
    func add(record: CKRecord) {
        do {try apply(record:record)} catch {print("Dialogue person receive failed")}
    }
    func apply(record: CKRecord) throws {
        guard let copy = record.copy() as? CKRecord, copy.recordType == recordType,
              copy.recordID.zoneID == zoneID, let name = copy["name"] as? String else {
            throw CharacterAliasError.stale
        }
        let aliases: [String]
        if copy.allKeys().contains("aliasesJSON") {
            guard let raw = copy["aliasesJSON"] as? String else {throw CharacterAliasError.stale}
            aliases = try CharacterAliases.decode(raw,canonical:name)
        } else {
            let realm = try Realm(configuration:base.realmConfiguration)
            realm.refresh()
            let prior = realm.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:copy.recordID.recordName)
            aliases = try CharacterAliases.normalized(prior.map {Array($0.aliases)} ?? [],canonical:name)
        }
        copy["aliases"] = aliases as CKRecordValue
        // Missing origin from an older writer must never make its record deletable.
        copy["aiReviewOrigin"] = (copy["aiReviewOrigin"] as? String ?? "") as CKRecordValue
        try base.apply(record:copy)
    }
}


/// Current chapter assignment value; hash and list travel together in one
/// IceCream-compatible field. This is the only assignment storage model.
@objc final class RealmManualDialogueChapterAssignments:Object {
    @objc dynamic var id=""
    @objc dynamic var novelID=""
    @objc dynamic var chapterNumber=0
    @objc dynamic var payload=Data()
    @objc dynamic var isDeleted=false
    override class func primaryKey()->String?{"id"}
    override static func indexedProperties()->[String]{["novelID","chapterNumber"]}
}
extension RealmManualDialogueChapterAssignments:CKRecordConvertible {}
extension RealmManualDialogueChapterAssignments:CKRecordRecoverable {}
extension RealmManualDialogueChapterAssignments:CanWriteIsDeleted {}

/// Device-local overwrite-only proof for a resumable direct AI run. Never
/// registered in IceCream or included in the external backup.
@objc final class RealmManualDialogueDirectCursor:Object {
    @objc dynamic var novelID=""
    @objc dynamic var runID=""
    @objc dynamic var chapter=0
    @objc dynamic var phase=""
    @objc dynamic var contentHash=""
    @objc dynamic var ruleIdentity=""
    override class func primaryKey()->String?{"novelID"}
}

/// Latest successful extraction for one chapter, including zero discoveries.
/// Hash and rule travel together as one IceCream value; old attempts are not retained.
@objc final class RealmManualDialoguePeopleCompletion:Object {
    @objc dynamic var id=""
    @objc dynamic var novelID=""
    @objc dynamic var chapter=0
    @objc dynamic var stamp=""
    @objc dynamic var isDeleted=false
    override class func primaryKey()->String?{"id"}
    override static func indexedProperties()->[String]{["novelID","chapter"]}
}
extension RealmManualDialoguePeopleCompletion:CKRecordConvertible {}
extension RealmManualDialoguePeopleCompletion:CKRecordRecoverable {}
extension RealmManualDialoguePeopleCompletion:CanWriteIsDeleted {}

/// Bounded device-local review suggestions; never registered with IceCream.
@objc final class RealmManualDialogueAliasReview:Object {
    @objc dynamic var novelID=""
    @objc dynamic var payload=Data()
    override class func primaryKey()->String?{"novelID"}
}

@objc final class RealmIrodoriVoiceAsset: Object {
    @objc dynamic var id = UUID().uuidString.lowercased()
    @objc dynamic var displayName = ""
    @objc dynamic var contentSHA256 = ""
    @objc dynamic var compatibilityJSON = ""
    @objc dynamic var voiceFile: CreamAsset?
    @objc dynamic var isDeleted = false
    @objc dynamic var updatedDate = Date()
    override class func primaryKey() -> String? { "id" }
    override static func indexedProperties() -> [String] { ["isDeleted", "contentSHA256"] }
}
extension RealmIrodoriVoiceAsset: CKRecordConvertible {}
extension RealmIrodoriVoiceAsset: CKRecordRecoverable {}
extension RealmIrodoriVoiceAsset: CanWriteIsDeleted {}

/// Voice tombstones survive IceCream cleanup so an offline/older client cannot revive a deleted UUID.
final class IrodoriVoiceSyncObject: DurablePrivateSyncable {
    private let base: SyncObject<RealmIrodoriVoiceAsset, Object, Object, Object>
    private let configuration: Realm.Configuration
    private let store: IrodoriVoiceAssetStore
    private var output: (([CKRecord], [CKRecord.ID]) -> Void)?
    init(configuration: Realm.Configuration, store: IrodoriVoiceAssetStore = .shared) {
        self.configuration = configuration; self.store = store
        base = SyncObject(realmConfiguration: configuration, type: RealmIrodoriVoiceAsset.self)
        base.pipeToEngine = { [weak self] records, deleted in self?.forward(records, deleted: deleted) }
    }
    private func forward(_ records: [CKRecord], deleted: [CKRecord.ID]) {
        guard let ids = try? store.deletedVoiceIDs() else { return }
        let extra = ids.map { CKRecord.ID(recordName: $0, zoneID: zoneID) }
        output?(records.filter { !ids.contains($0.recordID.recordName) }, Array(Set(deleted + extra)))
    }
    var recordType: String { base.recordType }
    var zoneID: CKRecordZone.ID { base.zoneID }
    var zoneChangesToken: CKServerChangeToken? { get { base.zoneChangesToken } set { base.zoneChangesToken = newValue } }
    var isCustomZoneCreated: Bool { get { base.isCustomZoneCreated } set { base.isCustomZoneCreated = newValue } }
    var pipeToEngine: (([CKRecord], [CKRecord.ID]) -> Void)? { get { output } set { output = newValue } }
    func registerLocalDatabase() { base.registerLocalDatabase() }
    func cleanUp() { if let realm = try? Realm(configuration: configuration) { try? store.reconcileDeletions(realm: realm) } }
    func resolvePendingRelationships() { base.resolvePendingRelationships() }
    func pushLocalObjectsToCloudKit() {
        guard let realm = try? Realm(configuration: configuration) else { return }
        try? store.reconcileDeletions(realm: realm)
        forward(realm.objects(RealmIrodoriVoiceAsset.self).filter("isDeleted = false").map { $0.record }, deleted: [])
    }
    func add(record: CKRecord) {
        do { try apply(record:record) } catch { print("Irodori voice receive failed: \(error)") }
    }
    func apply(record: CKRecord) throws {
        let realm = try Realm(configuration:configuration)
        try store.receiveCloudVoice(realm: realm, record: record)
        if try store.deletedVoiceIDs().contains(record.recordID.recordName) { forward([], deleted: [record.recordID]) }
    }
    func delete(recordID: CKRecord.ID) {
        do { try applyDeletion(recordID:recordID) } catch { print("Irodori voice deletion receive failed: \(error)") }
    }
    func applyDeletion(recordID: CKRecord.ID) throws {
        let realm = try Realm(configuration:configuration)
        try store.receiveRemoteDeletion(realm: realm, id: recordID.recordName)
    }
}
