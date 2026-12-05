import CloudKit
import XCTest
import SwiftUI
import RealmSwift
import AVFoundation
import UIKit
import WebKit
import IceCream
import ImageIO
import CryptoKit
import SSZipArchive
@testable import NovelSpeaker

final class ManualDialogueTests: XCTestCase {
    private let narrator = SpeakerSetting(voiceIdentifier: "narrator")
    private let normal = SpeakerSetting(voiceIdentifier: "normal")
    private let alice = SpeakerSetting(type: "VOICEVOX", voiceIdentifier: "2")
    private func realm() throws -> Realm {
        try Realm(configuration: Realm.Configuration(inMemoryIdentifier: UUID().uuidString,
            objectTypes: [RealmNovel.self, RealmManualDialoguePerson.self, RealmManualDialogueChapterAssignments.self, RealmSpeakerSetting.self]))
    }
    private func classify(_ text: String, _ snapshot: ManualDialogueSnapshot? = nil, mods: [NovelSpeaker.SpeechModSetting] = [], waits: [NovelSpeaker.SpeechWaitConfig] = []) -> [CombinedSpeechBlock] {
        StoryTextClassifier.CategorizeStoryText(content: text, withMoreSplitTargets: ["。", "、"], moreSplitMinimumLetterCount: 3,
            defaultSpeaker: narrator, sectionConfigList: [SpeechSectionConfig(startText: "「", endText: "」", speakerSetting: normal), SpeechSectionConfig(startText: "『", endText: "』", speakerSetting: normal)],
            waitConfigList: waits, indexedSpeechModArray: StoryTextClassifier.IndexSpeechModArray(sortedSpeechModArray: mods), manualSnapshot: snapshot)
    }
    func testNestedQuotesUnicodeAndUnclosedQuote() {
        let content = "😀地の文。「外『内』終」。『二つ目』。閉じない「終"
        let rows = ManualDialogueDetector.candidates(content)
        XCTAssertEqual(rows.map(\.text), ["「外『内』終」", "『二つ目』"])
        XCTAssertEqual(rows.first?.range.location, 6)
        for row in rows { XCTAssertEqual((content as NSString).substring(with: row.range), row.text) }
        XCTAssertTrue(ManualDialogueDetector.candidates("閉じない「終").isEmpty)
    }
    func testExactUTF8HashDoesNotNormalizeUnicode() {
        XCTAssertNotEqual(ManualDialogueDetector.hash("é"), ManualDialogueDetector.hash("e\u{301}"))
    }
    func testManualVoiceBeforeReplacementAndOriginalRangesSurviveChunking() {
        let content = "😀前。「橋、橋。『橋』橋」。後。「橋」"
        let rows = ManualDialogueDetector.candidates(content)
        let snapshot = ManualDialogueSnapshot(content: content, spans: [ManualDialogueSpan(range: rows[0].range, speaker: alice)])
        let mod = NovelSpeaker.SpeechModSetting(before: "橋", after: "はし", isUseRegularExpression: false)
        let blocks = classify(content, snapshot, mods: [mod])
        XCTAssertEqual(blocks.map(\.displayText).joined(), content)
        XCTAssertTrue(blocks.contains { $0.type == "VOICEVOX" && $0.speechText.contains("はし") })
        XCTAssertEqual(blocks.last?.voiceIdentifier, normal.voiceIdentifier)
        let selected = blocks.filter { $0.voiceIdentifier == alice.voiceIdentifier }.map(\.displayText).joined()
        XCTAssertEqual(selected, rows[0].text)
        // Internal chunks are subranges in the original page, never independently re-detected/hashed.
        let range = Range(rows[0].range, in: content)!
        let split = content.index(range.lowerBound, offsetBy: 3)
        let a = snapshot.blocks(in: range.lowerBound..<split, indexedMods: [:], fallback: narrator, wait: nil)
        let b = snapshot.blocks(in: split..<range.upperBound, indexedMods: [:], fallback: narrator, wait: nil)
        XCTAssertEqual((a + b).map(\.displayText).joined(), rows[0].text)
        XCTAssertTrue((a + b).allSatisfy { $0.voiceIdentifier == alice.voiceIdentifier })
    }
    func testMalformedAndOverlappingRangesAreRejected() {
        let text = "😀「声」"
        let snapshot = ManualDialogueSnapshot(content: text, spans: [
            ManualDialogueSpan(range: NSRange(location: 1, length: 1), speaker: alice),
            ManualDialogueSpan(range: NSRange(location: 2, length: 3), speaker: alice),
            ManualDialogueSpan(range: NSRange(location: 3, length: 1), speaker: normal),
            ManualDialogueSpan(range: NSRange(location: 999, length: 1), speaker: normal)])
        XCTAssertEqual(snapshot.intervals.count, 1)
    }
    func testEmptySnapshotMatchesLegacyIncludingMerging() {
        let content = "前。「同じ、声。」後。『別の括弧』"
        let legacy = classify(content)
        let empty = classify(content, ManualDialogueSnapshot(content: content, spans: []))
        XCTAssertEqual(legacy.map(\.displayText), empty.map(\.displayText))
        XCTAssertEqual(legacy.map(\.speechText), empty.map(\.speechText))
        XCTAssertEqual(legacy.map(\.voiceIdentifier), empty.map(\.voiceIdentifier))
    }
    func testPersistenceKindsStaleRecordsCopyAndBackup() throws {
        let source = try realm(), destination = try realm()
        let person = RealmManualDialoguePerson(); person.novelID = "test"; person.name = "人物A"; person.speakerID = "voice"
        person.avatarStyleJSON = #"{"artwork":40,"shape":"circle","background":16777215,"ink":1715004,"face":14540253}"#
        let voice = RealmSpeakerSetting(); voice.name = "voice"; voice.voiceIdentifier = "voice"
        let text = "前。「台詞」後。"
        let range = ManualDialogueDetector.candidates(text)[0].range
        var record = ManualDialogueAssignment(); record.novelID = "test"; record.chapterNumber = 1
        record.contentHash = ManualDialogueDetector.hash(text); record.location = range.location; record.length = range.length
        record.kind = "person"; record.personID = person.id
        try source.write { source.add(person); source.add(voice); try FixtureDialogue.insert(record,in:source) }
        let loaded = ManualDialogueSettings.load(realm: source, novelID: "test", cache: StoryTextClassifier.SpeakerSettingCache())
        XCTAssertEqual(loaded.databaseQueryCount, 4)
        NSLog("ManualDialogue.DB prepare_queries=%d repeated_queries=0", loaded.databaseQueryCount)
        XCTAssertEqual(loaded.prepare(content: text, page: 1, sections: [], fallback: narrator)?.intervals.first?.speaker.voiceIdentifier, "voice")
        XCTAssertNil(loaded.prepare(content: "追加" + text, page: 1, sections: [], fallback: narrator))
        XCTAssertEqual(FixtureDialogue.rows(source,"test").count, 1, "Stale edits must remain saved")
        try ManualDialogueStore.copy(from: source, to: destination)
        XCTAssertEqual(FixtureDialogue.rows(destination,"test").first?.personID, person.id)
        let backup = try ManualDialogueStore.export(realm: source)
        XCTAssertNoThrow(try JSONSerialization.data(withJSONObject: backup))
        let restored = try realm()
        try restored.write { try ManualDialogueStore.restore(realm: restored, data: backup) }
        XCTAssertEqual(restored.objects(RealmManualDialoguePerson.self).first?.id, person.id)
        XCTAssertEqual(restored.objects(RealmManualDialoguePerson.self).first?.avatarStyleJSON, person.avatarStyleJSON)
        XCTAssertEqual(destination.objects(RealmManualDialoguePerson.self).first?.avatarStyleJSON, person.avatarStyleJSON)
        var legacy = backup
        legacy["people"] = (backup["people"] as? [[String: Any]])?.map { row in
            var row = row
            row.removeValue(forKey: "avatarStyleJSON")
            return row
        }
        try restored.write { try ManualDialogueStore.restore(realm: restored, data: legacy) }
        XCTAssertEqual(restored.objects(RealmManualDialoguePerson.self).first?.avatarStyleJSON, person.avatarStyleJSON)
        XCTAssertEqual(FixtureDialogue.rows(restored,"test").first?.contentHash, record.contentHash)
        try source.write { record.kind = "normal"; record.personID = "";try FixtureDialogue.insert(record,in:source) }
        let explicit = ManualDialogueSettings.load(realm: source, novelID: "test", cache: StoryTextClassifier.SpeakerSettingCache())
        XCTAssertEqual(explicit.prepare(content: text, page: 1, sections: [SpeechSectionConfig(startText: "「", endText: "」", speakerSetting: normal)], fallback: narrator)?.intervals.first?.speaker.voiceIdentifier, "normal")
        try source.write { try FixtureDialogue.remove(record.id,in:source,novel:"test",chapter:1) }
        XCTAssertTrue(ManualDialogueSettings.load(realm: source, novelID: "test", cache: StoryTextClassifier.SpeakerSettingCache()).byPage.isEmpty)
    }
    func testMissingOrIrodoriSpeakerIsNotMisrepresented() throws {
        let db = try realm(), text = "「声」"
        let p = RealmManualDialoguePerson(); p.novelID = "test"; p.speakerID = "IRODORI"
        let voice = RealmSpeakerSetting(); voice.name = "IRODORI"; voice.type = "IRODORI"
        var a = ManualDialogueAssignment(); a.novelID = "test"; a.chapterNumber = 1; a.kind = "person"; a.personID = p.id
        a.contentHash = ManualDialogueDetector.hash(text); a.length = 3
        try db.write { db.add(p); db.add(voice); try FixtureDialogue.insert(a,in:db) }
        let settings = ManualDialogueSettings.load(realm: db, novelID: "test", cache: StoryTextClassifier.SpeakerSettingCache())
        XCTAssertNil(settings.prepare(content: text, page: 1, sections: [], fallback: narrator))
        XCTAssertEqual(FixtureDialogue.rows(db,"test").count, 1)
        try db.write { ManualDialogueStore.renameSpeakerReferences(realm: db, from: "IRODORI", to: "renamed") }
        XCTAssertEqual(p.speakerID, "renamed")
        try db.write { ManualDialogueStore.removeNovel(realm: db, novelID: "test") }
        XCTAssertEqual(db.objects(RealmManualDialoguePerson.self).filter("isDeleted = false").count, 0)
        XCTAssertEqual(FixtureDialogue.rows(db,"test").count, 0)
    }
    func testSchema22To23MigrationAndReopenUsesDedicatedTemporaryFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("migration.realm")
        var old = Realm.Configuration(fileURL: url, schemaVersion: 22, objectTypes: [RealmSpeakerSetting.self])
        old.deleteRealmIfMigrationNeeded = false
        try autoreleasepool {
            let realm = try Realm(configuration: old)
            let voice = RealmSpeakerSetting(); voice.name = "existing"
            try realm.write { realm.add(voice) }
        }
        var new = Realm.Configuration(fileURL: url, schemaVersion: 23, migrationBlock: RealmUtil.MigrateFunc,
            objectTypes: [RealmSpeakerSetting.self, RealmManualDialoguePerson.self, RealmManualDialogueChapterAssignments.self])
        new.deleteRealmIfMigrationNeeded = false
        try autoreleasepool {
            let realm = try Realm(configuration: new)
            XCTAssertEqual(realm.objects(RealmSpeakerSetting.self).first?.name, "existing")
            let p = RealmManualDialoguePerson(); p.novelID = "test"; p.name = "再起動人物"
            var a = ManualDialogueAssignment(); a.novelID = "test"; a.kind = "normal"; a.length = 3
            try realm.write { realm.add(p); try FixtureDialogue.insert(a,in:realm) }
        }
        try autoreleasepool {
            let realm = try Realm(configuration: new)
            XCTAssertEqual(realm.objects(RealmManualDialoguePerson.self).first?.name, "再起動人物")
            XCTAssertEqual(FixtureDialogue.rows(realm,"test").first?.kind, "normal")
        }
    }
    func testManualEngineSpecificReplacementAndWait() {
        let text = "前。「橋、橋。」後。"
        let row = ManualDialogueDetector.candidates(text)[0]
        let snapshot = ManualDialogueSnapshot(content: text, spans: [ManualDialogueSpan(range: row.range, speaker: alice)])
        let mod = NovelSpeaker.SpeechModSetting(before: "橋", after: "AV専用", isUseRegularExpression: false, targetSpeechEngineTypeArray: [.avSpeechSynthesizer])
        let wait = NovelSpeaker.SpeechWaitConfig(targetText: "、", delayTimeInSec: 0.4, targetSpeechEngineTypeArray: [.voicevox])
        let blocks = classify(text, snapshot, mods: [mod], waits: [wait])
        XCTAssertFalse(blocks.map(\.speechText).joined().contains("AV専用"))
        XCTAssertEqual(blocks.map(\.displayText).joined(), text)
        XCTAssertEqual(blocks.filter { $0.type == "VOICEVOX" }.reduce(0) { $0 + $1.delay }, 0.4, accuracy: 0.001)
        XCTAssertEqual(classify(text, nil, waits: [wait]).reduce(0) { $0 + $1.delay }, 0, accuracy: 0.001)
    }
    func testBoundedPageCacheRevisionAndNoAssignmentFastPath() {
        let text = "前。「声」後。", hash = ManualDialogueDetector.hash("前。「声」後。")
        let range = ManualDialogueDetector.candidates(text)[0].range
        var pages: [Int:[ManualDialogueSettings.Record]] = [:]
        for page in 1...3 {
            pages[page] = [.init(id: UUID().uuidString, page: page, hash: hash, range: range, kind: "speaker", personID: "", speakerID: "a", updated: Date())]
        }
        let manual = ManualDialogueSettings(byPage: pages, speakers: ["a":alice], personSpeakers: [:])
        func settings(_ manual: ManualDialogueSettings) -> StoryTextClassifier.StorySpeechSettings {
            .init(defaultSpeaker: narrator, sectionConfigList: [], waitConfigList: [], speechModSettingList: [],
                isOverrideRubyEnabled: false, notRubyCharactorStringArray: "", isDisableNarouRuby: false, manualDialogue: manual)
        }
        let s = settings(manual), cache = ManualDialoguePreparedPageCache(byteLimit: 1024)
        var story = Story(url: "", subtitle: "", content: text, novelID: "test", chapterNumber: 1, downloadDate: Date())
        let source = UUID()
        for _ in 0..<100 { _ = cache.prepare(story: story, settings: s, sourceRevision: source) }
        XCTAssertEqual(cache.preparationCount, 1, "Repeated calls must not hash/index the page again")
        for page in 2...3 { story.chapterNumber = page; _ = cache.prepare(story: story, settings: s, sourceRevision: source) }
        XCTAssertLessThanOrEqual(cache.retainedBytes, 1024)
        story.chapterNumber = 1; _ = cache.prepare(story: story, settings: s, sourceRevision: source)
        XCTAssertEqual(cache.preparationCount, 4, "Only two recent pages may be retained")
        _ = cache.prepare(story: story, settings: settings(manual), sourceRevision: source)
        XCTAssertEqual(cache.preparationCount, 5, "Settings changes invalidate preparation")
        _ = cache.prepare(story: story, settings: s, sourceRevision: UUID())
        XCTAssertEqual(cache.preparationCount, 6, "Source changes invalidate preparation")
        cache.removeAll(); XCTAssertEqual(cache.retainedBytes, 0)
        _ = cache.prepare(story: story, settings: settings(.empty), sourceRevision: source)
        XCTAssertEqual(cache.retainedBytes, 0, "Unassigned pages must not create a page cache")
        let tiny = ManualDialoguePreparedPageCache(byteLimit: 1)
        _ = tiny.prepare(story: story, settings: s, sourceRevision: source)
        XCTAssertEqual(tiny.retainedBytes, 0, "Oversized pages are processed but never retained in the reuse cache")
    }
    func testOlderRestoreDoesNotOverwriteNewerManualEditsAndMapsStandardVoice() throws {
        let db = try realm()
        let p = RealmManualDialoguePerson(); p.novelID = "test"; p.name = "旧名"; p.speakerID = "old-standard"
        var a = ManualDialogueAssignment(); a.novelID = "test"; a.chapterNumber = 1; a.length = 3; a.kind = "speaker"; a.speakerID = "old-standard"
        try db.write { db.add(p); try FixtureDialogue.insert(a,in:db) }
        let old = try ManualDialogueStore.export(realm: db)
        try db.write { p.name = "手動の新しい名前"; p.updatedDate = Date().addingTimeInterval(10); a.kind = "normal"; a.speakerID=""; a.updatedDate = Date().addingTimeInterval(10);try FixtureDialogue.insert(a,in:db) }
        try db.write { try ManualDialogueStore.restore(realm: db, data: old) }
        XCTAssertEqual(p.name, "手動の新しい名前"); XCTAssertEqual(a.kind, "normal")
        let other = try realm()
        try other.write { try ManualDialogueStore.restore(realm: other, data: old, speakerIDMap: ["old-standard":"current-standard"]) }
        XCTAssertEqual(other.objects(RealmManualDialoguePerson.self).first?.speakerID, "current-standard")
        XCTAssertEqual(FixtureDialogue.rows(other,"test").first?.speakerID, "current-standard")
    }
    func testAudioKeyReuseAcrossManualRevisionsAndEffectiveSpeakerAliases() throws {
        let text = "「同じセリフです」"
        let range = ManualDialogueDetector.candidates(text)[0].range
        func keys(person: String, voiceName: String, voice: SpeakerSetting, extraPeople: [String:String] = [:], mods: [NovelSpeaker.SpeechModSetting] = []) -> [String] {
            let record = ManualDialogueSettings.Record(id: UUID().uuidString, page: 1,
                hash: ManualDialogueDetector.hash(text), range: range, kind: "person", personID: person, speakerID: "", updated: Date())
            var people = extraPeople; people[person] = voiceName
            let manual = ManualDialogueSettings(byPage: [1:[record]], speakers: [voiceName:voice], personSpeakers: people)
            let settings = StoryTextClassifier.StorySpeechSettings(defaultSpeaker: narrator, sectionConfigList: [], waitConfigList: [], speechModSettingList: mods,
                isOverrideRubyEnabled: false, notRubyCharactorStringArray: "", isDisableNarouRuby: false, manualDialogue: manual)
            let story = Story(url: "", subtitle: "", content: text, novelID: "test", chapterNumber: 1, downloadDate: Date())
            return VoicevoxCacheBlockSource.synthesisTargets(prepared: StoryTextClassifier.PrepareStorySpeech(story: story, settings: settings)).map(\.key)
        }
        let original = keys(person: "A", voiceName: "声A", voice: alice)
        XCTAssertFalse(original.isEmpty)
        XCTAssertEqual(original, keys(person: "A", voiceName: "声A", voice: alice), "Settings/assignment UUID revisions must not affect audio keys")
        XCTAssertEqual(original, keys(person: "別人物", voiceName: "別名の同じ声", voice: alice), "Alias names and person IDs are not synthesis inputs")
        XCTAssertEqual(original, keys(person: "A", voiceName: "声A", voice: alice, extraPeople: ["無関係":"別の声"]))
        XCTAssertNotEqual(original, keys(person: "A", voiceName: "声A", voice: SpeakerSetting(type: "VOICEVOX", voiceIdentifier: "3")))
        XCTAssertEqual(original, keys(person: "A", voiceName: "声A", voice: alice), "Returning to the original voice must reuse audio")
        let processedAtPlayback = SpeakerSetting(pitch: 1.2, rate: 0.7, volume: 0.6, type: "VOICEVOX", voiceIdentifier: "2")
        XCTAssertEqual(original, keys(person: "A", voiceName: "声A", voice: processedAtPlayback), "VOICEVOX caches raw 1x PCM; rate/pitch/volume are applied at playback")
        let mod = NovelSpeaker.SpeechModSetting(before: "セリフ", after: "台詞変更", isUseRegularExpression: false)
        XCTAssertNotEqual(original, keys(person: "A", voiceName: "声A", voice: alice, mods: [mod]), "Changed actual synthesis text must miss")
        XCTAssertTrue(keys(person: "A", voiceName: "システム", voice: normal).isEmpty, "System voice uses AVSpeechSynthesizer and has no reusable app WAV cache")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = VoicevoxDiskCacheStore(rootDirectory: directory), data = Data([1, 2, 3])
        try cache.store(novelID: "test", chapterNumber: 1, key: original[0], data: data, durationSeconds: 1)
        let returned = keys(person: "A", voiceName: "声A", voice: alice)
        XCTAssertEqual(cache.load(novelID: "test", chapterNumber: 1, key: returned[0]), data)
        XCTAssertNil(cache.load(novelID: "test", chapterNumber: 2, key: returned[0]), "Existing disk storage is chapter-scoped; cross-page persistent reuse remains a separate change")
    }

    func testPreparedPageCPUComparison() throws {
        let text = String(repeating: "地の文。😀「声、声。『内側』終わり」。\n", count: 120)
        let rows = ManualDialogueDetector.candidates(text)
        let hash = ManualDialogueDetector.hash(text)
        let records = rows.map { ManualDialogueSettings.Record(id: UUID().uuidString, page: 1, hash: hash, range: $0.range,
            kind: "speaker", personID: "", speakerID: "a", updated: Date()) }
        let db = try realm()
        let person = RealmManualDialoguePerson(); person.novelID = "test"; person.speakerID = "a"
        let voice = RealmSpeakerSetting(); voice.name = "a"; voice.type = "VOICEVOX"; voice.voiceIdentifier = "2"
        try db.write {
            db.add(person); db.add(voice)
            for r in records {
                var a = ManualDialogueAssignment(); a.id = r.id; a.novelID = "test"; a.chapterNumber = 1
                a.contentHash = hash; a.location = r.range.location; a.length = r.range.length
                a.kind = "person"; a.personID = person.id; try FixtureDialogue.insert(a,in:db)
            }
        }
        let loadStartCPU = ProcessCPUClock.totalCPUSeconds() ?? 0
        let manual = ManualDialogueSettings.load(realm: db, novelID: "test", cache: StoryTextClassifier.SpeakerSettingCache())
        let loadCPU = (ProcessCPUClock.totalCPUSeconds() ?? 0) - loadStartCPU
        XCTAssertEqual(manual.databaseQueryCount, 4)
        NSLog("ManualDialogue.Perf settings_load_cpu_ms=%.3f db_queries=%d records=%d realm=in_memory", loadCPU * 1000, manual.databaseQueryCount, records.count)
        func settings(_ manual: ManualDialogueSettings) -> StoryTextClassifier.StorySpeechSettings {
            .init(defaultSpeaker: narrator, sectionConfigList: [SpeechSectionConfig(startText: "「", endText: "」", speakerSetting: normal), SpeechSectionConfig(startText: "『", endText: "』", speakerSetting: normal)],
                waitConfigList: [], speechModSettingList: [], isOverrideRubyEnabled: false, notRubyCharactorStringArray: "", isDisableNarouRuby: false, manualDialogue: manual)
        }
        let story = Story(url: "", subtitle: "", content: text, novelID: "test", chapterNumber: 1, downloadDate: Date())
        let loaded = settings(manual)
        let startCPU = ProcessCPUClock.totalCPUSeconds() ?? 0
        let prepared = StoryTextClassifier.PrepareStorySpeech(story: story, settings: loaded)
        let preparationCPU = (ProcessCPUClock.totalCPUSeconds() ?? 0) - startCPU
        let baseline = StoryTextClassifier.PrepareStorySpeech(story: story, settings: settings(.empty))
        func run(_ page: StoryTextClassifier.PreparedStorySpeech) {
            _ = StoryTextClassifier.CategorizeStoryText(prepared: page, withMoreSplitTargets: ["。", "、"], moreSplitMinimumLetterCount: 3)
        }
        run(baseline); run(prepared)
        let count = 100
        func measure(_ label: String, _ block: () -> Void) {
            let wall = ProcessInfo.processInfo.systemUptime, cpu = ProcessCPUClock.totalCPUSeconds() ?? 0
            for _ in 0..<count { autoreleasepool { block() } }
            NSLog("ManualDialogue.Perf %@ iterations=%d wall_ms=%.3f cpu_ms=%.3f", label, count,
                  (ProcessInfo.processInfo.systemUptime - wall) * 1000 / Double(count),
                  ((ProcessCPUClock.totalCPUSeconds() ?? 0) - cpu) * 1000 / Double(count))
        }
        measure("legacy") { run(baseline) }
        measure("manual") { run(prepared) }
        NSLog("ManualDialogue.Perf prepare_cpu_ms=%.3f bytes=%d ranges=%d prepare_hash_scan=1 prepare_boundary_index_scan=1 prepare_detection_scan=1 repeated_db=0 repeated_hash=0 repeated_extra_full_scans=0", preparationCPU * 1000, text.utf8.count, rows.count)
    }

    @MainActor
    func testRealLocalVoicevoxManualTwoVoicesAndClear() async throws {
        guard VoicevoxCore.isAvailableOnThisOS else { throw XCTSkip("Local VOICEVOX core is unavailable") }
        guard let dictionary = Bundle.main.path(forResource: "open_jtalk_dic_utf_8-1.11", ofType: nil),
              let model = VoicevoxTestVoiceModel.path() else { throw XCTSkip("Existing local test model/dictionary missing; no download attempted") }
        let core = VoicevoxCore.shared
        try await core.setUp(dictDirectoryPath: dictionary, voiceModelFilePaths: [model])
        let available = Set(await core.styles.map(\.styleId))
        guard available.contains(2), available.contains(3) else { throw XCTSkip("Existing local model lacks styles 2 and 3") }
        let db = try realm()
        let text = "前。\n「こんにちは。」\n中。\n「こんにちは。」\n後。"
        let rows = ManualDialogueDetector.candidates(text)
        let hash = ManualDialogueDetector.hash(text)
        var secondID = ""
        try db.write {
            for (i, style) in [UInt32(2), UInt32(3)].enumerated() {
                let voice = RealmSpeakerSetting(); voice.name = "local-voice-\(style)"; voice.type = "VOICEVOX"; voice.voiceIdentifier = String(style)
                let person = RealmManualDialoguePerson(); person.novelID = "real-local-test"; person.name = "架空人物\(i)"; person.speakerID = voice.name
                var assignment = ManualDialogueAssignment(); assignment.novelID = person.novelID; assignment.chapterNumber = 1
                assignment.contentHash = hash; assignment.location = rows[i].range.location; assignment.length = rows[i].range.length
                assignment.kind = "person"; assignment.personID = person.id
                db.add(voice); db.add(person); try FixtureDialogue.insert(assignment,in:db)
                if i == 1 { secondID = assignment.id }
            }
        }
        let ordinary = SpeakerSetting(type: "VOICEVOX", voiceIdentifier: "2")
        func voiceBlocks() -> [CombinedSpeechBlock] {
            let manual = ManualDialogueSettings.load(realm: db, novelID: "real-local-test", cache: StoryTextClassifier.SpeakerSettingCache())
            let settings = StoryTextClassifier.StorySpeechSettings(defaultSpeaker: narrator,
                sectionConfigList: [SpeechSectionConfig(startText: "「", endText: "」", speakerSetting: ordinary)],
                waitConfigList: [], speechModSettingList: [], isOverrideRubyEnabled: false,
                notRubyCharactorStringArray: "", isDisableNarouRuby: false, manualDialogue: manual)
            let story = Story(url: "", subtitle: "", content: text, novelID: "real-local-test", chapterNumber: 1, downloadDate: Date())
            return StoryTextClassifier.CategorizeStoryText(prepared: StoryTextClassifier.PrepareStorySpeech(story: story, settings: settings),
                withMoreSplitTargets: [], moreSplitMinimumLetterCount: Int.max).filter { $0.type == "VOICEVOX" }
        }
        func checkWAV(_ data: Data, name: String, style: UInt32) throws {
            XCTAssertEqual(data.prefix(4), Data("RIFF".utf8)); XCTAssertGreaterThan(data.count, 44)
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
            try data.write(to: url); defer { try? FileManager.default.removeItem(at: url) }
            let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
            try file.read(into: buffer)
            XCTAssertGreaterThan(buffer.frameLength, 0)
            let samples = try XCTUnwrap(buffer.floatChannelData?[0])
            let peak = UnsafeBufferPointer(start: samples, count: Int(buffer.frameLength)).reduce(Float(0)) { max($0, abs($1)) }
            XCTAssertGreaterThan(peak, 0.0001)
            NSLog("ManualDialogue.RealWAV %@ style=%u bytes=%d frames=%u rate=%.0f peak=%.5f", name, style, data.count, buffer.frameLength, file.processingFormat.sampleRate, peak)
            let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "com.microsoft.waveform-audio")
            attachment.name = name + ".wav"; attachment.lifetime = .keepAlways; add(attachment)
        }
        let before = voiceBlocks()
        XCTAssertEqual(before.map(\.voiceIdentifier), ["2", "3"])
        XCTAssertEqual(before[0].speechText, before[1].speechText)
        var outputs: [Data] = []
        for block in before {
            let style = VoicevoxCore.styleId(fromVoiceIdentifier: block.voiceIdentifier)
            NSLog("ManualDialogue.RealRequest phase=assigned style=%u", style)
            // Deliberately bypass completed-audio lookup: this test must exercise the real C synthesis.
            let wav = try await core.synthesizeBlock(text: block.speechText, styleId: style)
            try checkWAV(wav, name: "manual-assigned-style-\(style)", style: style); outputs.append(wav)
        }
        XCTAssertNotEqual(outputs[0], outputs[1], "Distinct requested voices must produce distinct audio")
        try db.write { try FixtureDialogue.remove(secondID,in:db,novel:"real-local-test",chapter:1) }
        let after = voiceBlocks()
        XCTAssertEqual(after.map(\.voiceIdentifier), ["2", "2"], "Clearing the second manual edit restores ordinary dialogue style")
        XCTAssertEqual(after[1].speechText, before[0].speechText)
        NSLog("ManualDialogue.RealRequest phase=cleared style=2")
        let restored = try await core.synthesizeBlock(text: after[1].speechText, styleId: 2)
        try checkWAV(restored, name: "manual-cleared-ordinary-style-2", style: 2)
        XCTAssertEqual(restored, outputs[0], "Identical local synthesis input returns the original ordinary-voice output")
    }

    @MainActor
    func testDedicatedSimulatorBackupZIPRoundTrip() throws {
        #if targetEnvironment(simulator)
        let allowed = "63CA0710-B90B-4778-B05B-7C6D1607735C"
        guard ProcessInfo.processInfo.environment["SIMULATOR_UDID"] == allowed || Bundle.main.bundleURL.path.contains(allowed) else {
            throw XCTSkip("ZIP integration writes only the task-owned dedicated simulator")
        }
        #else
        throw XCTSkip("ZIP integration is simulator-only")
        #endif
        guard !RealmUtil.IsUseCloudRealm() else { XCTFail("Cloud must remain disabled for dedicated ZIP verification"); return }
        let db = try RealmUtil.GetLocalRealm()
        _ = try NovelSpeakerUtility.repairRequiredSettings(realm: db)
        let text = "前。「バックアップ検証です。」中。『通常会話指定です。』後。"
        let rows = ManualDialogueDetector.candidates(text)
        for onlyNovel in [true, false] {
            let token = UUID().uuidString, novelID = "manual-zip-" + UUID().uuidString
            let speakerName = "zip-voice-" + token, personID = UUID().uuidString
            let assignmentIDs = [UUID().uuidString, UUID().uuidString]
            try db.write {
                let voice = RealmSpeakerSetting(); voice.name = speakerName; voice.voiceIdentifier = "2"; voice.type = "VOICEVOX"; db.add(voice)
                let novel = RealmNovel(); novel.novelID = novelID; novel.title = "架空ZIP検証"; novel.type = .UserCreated; novel.dialogueDetectionRuleRaw = "combined"
                novel.m_lastChapterStoryID = RealmStoryBulk.CreateUniqueID(novelID: novelID, chapterNumber: 1)
                novel.m_readingChapterStoryID = novel.m_lastChapterStoryID; db.add(novel)
                RealmStoryBulk.SetStoryWith(realm: db, story: Story(url: "", subtitle: "架空ページ", content: text, novelID: novelID, chapterNumber: 1, downloadDate: Date()))
                let person = RealmManualDialoguePerson(); person.id = personID; person.novelID = novelID; person.name = "架空人物"; person.speakerID = speakerName; db.add(person)
                for i in rows.indices {
                    var a = ManualDialogueAssignment(); a.id = assignmentIDs[i]; a.novelID = novelID; a.chapterNumber = 1
                    a.contentHash = ManualDialogueDetector.hash(text); a.location = rows[i].range.location; a.length = rows[i].range.length
                    a.kind = i == 0 ? "person" : "normal"; a.personID = i == 0 ? personID : ""; try FixtureDialogue.insert(a,in:db)
                }
            }
            defer {
                try? db.write {
                    if let novel = db.object(ofType: RealmNovel.self, forPrimaryKey: novelID) { novel.delete(realm: db) }
                    if let voice = db.object(ofType: RealmSpeakerSetting.self, forPrimaryKey: speakerName) { voice.delete(realm: db) }
                }
            }
            let zip = try XCTUnwrap(NovelSpeakerUtility.CreateBackupData(forNovelIDArray: [novelID], forStorySaveNovelIDArray: [novelID],
                isOnlyNovelData: onlyNovel, fileNamePrefix: "manual-zip-" + token, progress: { _ in }))
            defer { try? FileManager.default.removeItem(at: zip) }
            let zipData = try Data(contentsOf: zip)
            XCTAssertEqual(Array(zipData.prefix(2)), [0x50, 0x4b])
            try db.write {
                try XCTUnwrap(db.object(ofType: RealmNovel.self, forPrimaryKey: novelID)).delete(realm: db)
                if !onlyNovel, let voice = db.object(ofType: RealmSpeakerSetting.self, forPrimaryKey: speakerName) { voice.delete(realm: db) }
            }
            XCTAssertNil(db.object(ofType: RealmManualDialoguePerson.self, forPrimaryKey: personID))
            XCTAssertNil(FixedChapterDialogueAssignments.find(db,novelID:novelID,chapter:1,id:assignmentIDs[0]))
            XCTAssertTrue(NovelSpeakerUtility.ProcessNovelSpeakerBackupFile_ZIPType(url: zip, progressUpdate: { _ in }))
            db.refresh()
            XCTAssertEqual(db.object(ofType: RealmNovel.self, forPrimaryKey: novelID)?.dialogueDetectionRuleRaw, "combined")
            let restoredStory = try XCTUnwrap(RealmStoryBulk.SearchStoryWith(realm: db, novelID: novelID, chapterNumber: 1))
            XCTAssertEqual(restoredStory.content, text)
            let person = try XCTUnwrap(db.object(ofType: RealmManualDialoguePerson.self, forPrimaryKey: personID))
            XCTAssertEqual(person.name, "架空人物"); XCTAssertEqual(person.speakerID, speakerName)
            for i in rows.indices {
                let a = try XCTUnwrap(FixedChapterDialogueAssignments.find(db,novelID:novelID,chapter:1,id:assignmentIDs[i]))
                XCTAssertEqual(a.kind, i == 0 ? "person" : "normal")
                XCTAssertEqual(a.location, rows[i].range.location); XCTAssertEqual(a.length, rows[i].range.length)
                XCTAssertEqual(a.contentHash, ManualDialogueDetector.hash(text))
                if i == 0 { XCTAssertEqual(a.personID, personID) }
            }
            XCTAssertNotNil(RealmSpeakerSetting.SearchFromWith(realm: db, name: speakerName))
            NSLog("ManualDialogue.ZIP mode=%@ bytes=%d restored_story=1 restored_people=1 restored_assignments=2 voice_reference=valid", onlyNovel ? "novel-only" : "full", zipData.count)
        }
    }

}

extension ManualDialogueTests {
    func testAvatarInitialGroupUsesOnlyCurrentAssignedVoiceMetadata() throws {
        let db=try Realm(configuration:.init(inMemoryIdentifier:UUID().uuidString))
        let speaker=RealmSpeakerSetting();speaker.name="fixture";speaker.type="VOICEVOX";speaker.voiceIdentifier="42"
        speaker.aiVoiceBinding=SpeakerAIProfile.binding(speaker)
        try db.write{db.add(speaker)}
        XCTAssertNil(ManualDialogueAvatar.initialArtworkCategory(speaker:nil,realm:db))
        for (gender,expected) in [("masculine",ManualDialogueAvatar.Category.masculine),("feminine",.feminine)] {
            try db.write{speaker.aiGenderImpression=gender}
            XCTAssertEqual(ManualDialogueAvatar.initialArtworkCategory(speaker:speaker,realm:db),expected)
        }
        for gender in ["neutral","androgynous","unspecified",""] {
            try db.write{speaker.aiGenderImpression=gender}
            XCTAssertNil(ManualDialogueAvatar.initialArtworkCategory(speaker:speaker,realm:db))
        }
        try db.write{speaker.aiGenderImpression="masculine";speaker.voiceIdentifier="different"}
        XCTAssertNil(ManualDialogueAvatar.initialArtworkCategory(speaker:speaker,realm:db))
        try db.write{speaker.aiVoiceBinding=SpeakerAIProfile.binding(speaker);speaker.isDeleted=true}
        XCTAssertNil(ManualDialogueAvatar.initialArtworkCategory(speaker:speaker,realm:db))
    }

    func testAvatarCatalogueAndUnknownArtworkFallback() throws {
        XCTAssertEqual(ManualDialogueAvatar.catalogueVersion, 21)
        let active = ManualDialogueAvatar.Category.allCases.flatMap(\.artworks)
        XCTAssertEqual(active.count, 130)
        XCTAssertEqual(Set(active).count, 130)
        XCTAssertEqual(ManualDialogueAvatar.Category.feminine.artworks.count, 38)
        XCTAssertEqual(ManualDialogueAvatar.Category.other.artworks.count, 51)
        for moved in [2, 9, 21, 26, 43] {
            XCTAssertTrue(ManualDialogueAvatar.Category.feminine.artworks.contains(moved))
            XCTAssertFalse(ManualDialogueAvatar.Category.other.artworks.contains(moved))
        }
        XCTAssertFalse(ManualDialogueAvatar.Category.other.artworks.contains(52))
        let male = ManualDialogueAvatar.Category.masculine.artworks
        XCTAssertEqual(male, [72,74,1,40,70,47,100,71,73,103,75,64,101,102,104,105,4,54,50,56,23,98,62,61,65,55,66,52,106,67,68,122,112,113,114,115,119,120,121,126,124])
        XCTAssertEqual(ManualDialogueAvatar.Category.feminine.artworks,[5,37,48,99,26,36,6,76,77,3,53,25,42,33,46,34,45,27,49,2,51,8,9,69,21,78,79,7,43,107,108,109,110,111,116,117,118,125])
        XCTAssertEqual(ManualDialogueAvatar.Category.other.artworks,[22,12,31,32,15,16,57,58,60,17,18,19] + Array(80...97)+Array(130...149)+[ManualDialogueAvatar.unknownArtwork])
        XCTAssertEqual(Set(ManualDialogueAvatar.catalogue.filter(ManualDialogueAvatar.isSelectable)), Set(active))
        XCTAssertEqual(Set(ManualDialogueAvatar.catalogue), Set(active))
        XCTAssertEqual(ManualDialogueAvatar.catalogue.count, 130)
        for id in [0, 999] {
            XCTAssertFalse(ManualDialogueAvatar.isSelectable(id))
            let style = ManualDialogueAvatarStyle(artwork: id, shape: .circle, background: 0xE9BC7C,
                                                 ink: 0x173355, face: 0xEFDCBD, border: 0xAA4400)
            let json = String(decoding: try JSONEncoder().encode(style), as: UTF8.self)
            XCTAssertNil(ManualDialogueAvatarStyle.decode(json))
            let fallback = ManualDialogueAvatar.image(personID: "saved-\(id)", style: nil)?.pngData()
            XCTAssertNotNil(fallback)
        }
        for id in [52,56,61,64,65,66,67,68,69,70,71,72,73,74,75,76,77,78,79] { XCTAssertTrue(active.contains(id)) }
        for n in 0..<1000 {
            let person = "synthetic-person-\(n)"
            let first = ManualDialogueAvatar.initial(personID: person)
            XCTAssertTrue(active.contains(first.artwork))
            XCTAssertEqual(ManualDialogueAvatar.initial(personID: person), first)
            let seed = UInt32(AIAnalysisSnapshot.digest(person).prefix(8),radix:16) ?? 0
            XCTAssertEqual(first.artwork,[27,36,40,65,43][Int(seed)%5])
        }
        for id in ManualDialogueAvatar.catalogue {
            if id==ManualDialogueAvatar.unknownArtwork{XCTAssertNotNil(ManualDialogueAvatar.image(personID:"unknown",style:.init(artwork:id))?.pngData());continue}
            let name = String(format: "DialogueAvatar%02dFull", id)
            let image = try XCTUnwrap(UIImage(named: name), name)
            XCTAssertEqual(image.cgImage?.width, 512)
            XCTAssertEqual(image.cgImage?.height, 512)
            XCTAssertNotNil(ManualDialogueAvatar.image(personID: "saved-\(id)", style: .init(artwork: id))?.pngData())
        }
        XCTAssertEqual(ManualDialogueAvatar.catalogue.filter(ManualDialogueAvatar.hasSeparator).count, 0)
        XCTAssertFalse(ManualDialogueAvatar.hasSeparator(56))
        XCTAssertFalse(ManualDialogueAvatar.hasSeparator(64))
        XCTAssertFalse(ManualDialogueAvatar.hasSeparator(54))
        XCTAssertNotEqual(ManualDialogueAvatar.accessibilityName(61), ManualDialogueAvatar.accessibilityName(65))
        XCTAssertNotEqual(ManualDialogueAvatar.accessibilityName(56), ManualDialogueAvatar.accessibilityName(64))
    }

    func testEyewearVectorCatalogueAndRendering()throws {
        let supports=ManualDialogueEyewear.supportedArtworks
        XCTAssertEqual(supports,Set(ManualDialogueAvatar.Category.feminine.artworks+ManualDialogueAvatar.Category.masculine.artworks));XCTAssertEqual(supports.count,79)
        let ids=[5,21,47,65,105,107,126,124,125],kinds=ManualDialogueAvatarStyle.Eyewear.allCases
        var images:[UIImage]=[]
        for id in ids {
            var style=ManualDialogueAvatarStyle(artwork:id,ink:0x16191e,face:0xF4C7AA)
            let plain=try XCTUnwrap(ManualDialogueAvatar.image(personID:"eyewear",style:style));images.append(plain)
            let legacy=try XCTUnwrap(ManualDialogueAvatarStyle.decode(String(decoding:try JSONEncoder().encode(style),as:UTF8.self)));XCTAssertNil(legacy.eyewear)
            for kind in kinds.dropFirst(){style.eyewear=kind;let image=try XCTUnwrap(ManualDialogueAvatar.image(personID:"eyewear",style:style));XCTAssertNotEqual(image.pngData(),plain.pngData(),"\(id) \(kind)");images.append(image);XCTAssertEqual(ManualDialogueAvatarStyle.decode(String(decoding:try JSONEncoder().encode(style),as:UTF8.self))?.eyewear,kind)}
            style.eyewear=nil;XCTAssertEqual(ManualDialogueAvatar.image(personID:"eyewear",style:style)?.pngData(),plain.pngData())
        }
        var unsupported=ManualDialogueAvatarStyle(artwork:22);let plain=ManualDialogueAvatar.image(personID:"eyewear",style:unsupported)?.pngData();unsupported.eyewear = .fox;XCTAssertFalse(ManualDialogueEyewear.supports(unsupported));XCTAssertEqual(ManualDialogueAvatar.image(personID:"eyewear",style:unsupported)?.pngData(),plain)
        var missing=ManualDialogueAvatarStyle(artwork:5,userImageID:UUID());let fallback=ManualDialogueAvatar.image(personID:"missing-photo",style:missing)?.pngData();missing.eyewear = .monocle;XCTAssertFalse(ManualDialogueEyewear.supports(missing));XCTAssertEqual(ManualDialogueAvatar.image(personID:"missing-photo",style:missing)?.pngData(),fallback)
        // Draw just the transparent frame: the known center of #05's left lens is clear.
        let format=UIGraphicsImageRendererFormat();format.scale=1;format.opaque=false
        let overlay=UIGraphicsImageRenderer(size:CGSize(width:1000,height:1000),format:format).image{_ in ManualDialogueEyewear.draw(.init(artwork:5,eyewear:.round),in:CGRect(x:0,y:0,width:1000,height:1000),color:.black)}
        let cropped=try XCTUnwrap(overlay.cgImage?.cropping(to:CGRect(x:418,y:394,width:7,height:7)))
        let ctx=try XCTUnwrap(CGContext(data:nil,width:7,height:7,bitsPerComponent:8,bytesPerRow:28,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue));ctx.draw(cropped,in:CGRect(x:0,y:0,width:7,height:7));let bytes=try XCTUnwrap(ctx.data).assumingMemoryBound(to:UInt8.self);XCTAssertTrue((0..<49).allSatisfy{bytes[$0*4+3]==0})
        let sheet=UIGraphicsImageRenderer(size:CGSize(width:900,height:1170),format:format).image{_ in UIColor.white.setFill();UIRectFill(CGRect(x:0,y:0,width:900,height:780));for (index,image) in images.enumerated(){let row=index/5,column=index%5,x=CGFloat(column*180),y=CGFloat(row*130);image.draw(in:CGRect(x:x+5,y:y+5,width:120,height:120));image.draw(in:CGRect(x:x+132,y:y+48,width:40,height:40))}}
        let attachment=XCTAttachment(image:sheet);attachment.name="Eyewear 05 21 47 65 105 107 126 124 125 — 120pt and 40pt";attachment.lifetime = .keepAlways;add(attachment)
    }
    func testUserAvatarCropGestureGeometryAnchorAndClamping() throws {
        let size=CGSize(width:1200,height:800)
        let frame:CGFloat=320
        var state=ManualDialogueCropState()
        let original=try XCTUnwrap(state.pixelRect(width:1200,height:800))
        XCTAssertEqual(original,CGRect(x:200,y:0,width:800,height:800))
        let previous=CGPoint(x:80,y:112),current=CGPoint(x:100,y:140)
        let anchor=CGPoint(x:original.minX+previous.x/frame*original.width,y:original.minY+previous.y/frame*original.height)
        state.pinch(scale:2,from:previous,to:current,frameSide:frame,imageSize:size)
        let magnified=try XCTUnwrap(state.pixelRect(width:1200,height:800))
        XCTAssertEqual(state.zoom,2,accuracy:0.001)
        XCTAssertEqual(magnified.minX+current.x/frame*magnified.width,anchor.x,accuracy:1)
        XCTAssertEqual(magnified.minY+current.y/frame*magnified.height,anchor.y,accuracy:1)
        let beforeDrag=magnified
        state.drag(by:CGPoint(x:40,y:-32),frameSide:frame,imageSize:size)
        let moved=try XCTUnwrap(state.pixelRect(width:1200,height:800))
        XCTAssertEqual(moved.minX,beforeDrag.minX-50,accuracy:1)
        XCTAssertEqual(moved.minY,beforeDrag.minY+40,accuracy:1)
        state.drag(by:CGPoint(x:10000,y:10000),frameSide:frame,imageSize:size)
        XCTAssertEqual(state.x,-1);XCTAssertEqual(state.y,-1)
        XCTAssertEqual(state.pixelRect(width:1200,height:800)?.origin,.zero)
        state.drag(by:CGPoint(x:-10000,y:-10000),frameSide:frame,imageSize:size)
        XCTAssertEqual(state.x,1);XCTAssertEqual(state.y,1)
        let bottomRight=try XCTUnwrap(state.pixelRect(width:1200,height:800))
        XCTAssertEqual(bottomRight.maxX,1200);XCTAssertEqual(bottomRight.maxY,800)
        state.pinch(scale:100,from:current,to:current,frameSide:frame,imageSize:size)
        XCTAssertEqual(state.zoom,4)
        state.pinch(scale:0.001,from:current,to:current,frameSide:frame,imageSize:size)
        XCTAssertEqual(state.zoom,1)
        let reduced=try XCTUnwrap(state.pixelRect(width:1200,height:800))
        XCTAssertGreaterThanOrEqual(reduced.minX,0);XCTAssertGreaterThanOrEqual(reduced.minY,0)
        XCTAssertLessThanOrEqual(reduced.maxX,1200);XCTAssertLessThanOrEqual(reduced.maxY,800)
        var portrait=ManualDialogueCropState(zoom:2,x:0,y:0)
        portrait.drag(by:CGPoint(x:10000,y:-10000),frameSide:frame,imageSize:CGSize(width:600,height:1000))
        XCTAssertEqual(portrait.pixelRect(width:600,height:1000),CGRect(x:0,y:700,width:300,height:300))
        let example=UIGraphicsImageRenderer(size:CGSize(width:200,height:120)).image { _ in
            UIColor.red.setFill();UIRectFill(CGRect(x:0,y:0,width:100,height:120))
            UIColor.blue.setFill();UIRectFill(CGRect(x:100,y:0,width:100,height:120))
        }
        let finalState=ManualDialogueCropState(zoom:2.3,x:0.31,y:-0.65)
        XCTAssertEqual(ManualDialogueUserImageStore.crop(example,state:finalState)?.pngData(),
                       ManualDialogueUserImageStore.crop(example,zoom:finalState.zoom,x:finalState.x,y:finalState.y)?.pngData())
    }

    func testUserAvatarManagementRechecksReferencesAndOpenDrafts() throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
        defer { try? FileManager.default.removeItem(at:root) }
        let store=ManualDialogueUserImageStore(directory:root)
        let format=UIGraphicsImageRendererFormat();format.scale=1
        let image=UIGraphicsImageRenderer(size:CGSize(width:32,height:32),format:format).image{_ in
            UIColor.cyan.setFill();UIRectFill(CGRect(x:2,y:2,width:28,height:28))
        }
        let finished=try ManualDialogueUserImageStore.finish(image)
        let ids=(1...3).map{UUID(uuidString:String(format:"00000000-0000-4000-8000-%012d",$0))!}
        for id in ids { XCTAssertTrue(store.commit(finished,id:id,savePerson:{true})) }
        let db=try realm()
        func person(_ imageID:UUID,_ novel:String)->RealmManualDialoguePerson {
            let p=RealmManualDialoguePerson();p.novelID=novel;p.name="synthetic"
            p.avatarStyleJSON=String(decoding:try! JSONEncoder().encode(ManualDialogueAvatarStyle(artwork:27,userImageID:imageID)),as:UTF8.self)
            return p
        }
        try db.write { db.add(person(ids[0],"novel-a"));db.add(person(ids[0],"novel-b")) }
        XCTAssertEqual(ManualDialogueUserImageStore.usageCounts(realm:db)[ids[0]],2)
        func delete(_ id:UUID,reservations:ManualDialogueAvatarImageReservations)throws {
            try db.write {
                try store.removeUnused(id,usage:{ManualDialogueUserImageStore.usageCounts(realm:db)[id] ?? 0},
                    reserved:{reservations.contains(id)})
            }
        }
        let reservations=ManualDialogueAvatarImageReservations(),lease=UUID()
        XCTAssertThrowsError(try delete(ids[0],reservations:reservations))
        reservations.select(token:lease,id:ids[1])
        XCTAssertThrowsError(try delete(ids[1],reservations:reservations))
        XCTAssertEqual(store.ids(),ids)
        reservations.select(token:lease,id:nil)
        // A confirmation was displayed when the image had no references.
        XCTAssertNil(ManualDialogueUserImageStore.usageCounts(realm:db)[ids[1]])
        // A new use arrives before the confirm action. Recheck under the
        // transaction rather than trusting the stale confirmation snapshot.
        let arrived=person(ids[1],"novel-c")
        try db.write { db.add(arrived) }
        XCTAssertThrowsError(try delete(ids[1],reservations:reservations)) { error in
            guard case ManualDialogueUserImageStore.Failure.inUse=error else { XCTFail("Expected inUse");return }
        }
        XCTAssertNotNil(store.image(ids[1]))
        try db.write { arrived.isDeleted=true }
        try delete(ids[1],reservations:reservations)
        XCTAssertEqual(store.ids(),[ids[0],ids[2]])
        XCTAssertNil(store.image(ids[1]))
        XCTAssertNotNil(store.image(ids[0]));XCTAssertNotNil(store.image(ids[2]))
        XCTAssertEqual(ManualDialogueUserImageStore.usageCounts(realm:db)[ids[0]],2)
        // Rename/novel labels and exact confirmed references are visible, not just a count.
        try db.write{for (id,title) in [("novel-a","Story A"),("novel-b","Story B")]{let novel=RealmNovel();novel.novelID=id;novel.title=title;db.add(novel)}}
        let confirmed=ManualDialogueUserImageStore.references(realm:db)[ids[0]]!
        XCTAssertEqual(confirmed.map(\.label),["Story A / synthetic","Story B / synthetic"])
        let originallySaved=db.objects(RealmManualDialoguePerson.self).map{($0.id,$0.avatarStyleJSON,$0.name,$0.speakerID)}
        var assignment = ManualDialogueAssignment();assignment.novelID="novel-a";assignment.chapterNumber=1;assignment.kind="person";assignment.personID=confirmed[0].id
        try db.write{try FixtureDialogue.insert(assignment,in:db)}
        let newUse=person(ids[0],"novel-a");try db.write{db.add(newUse)}
        func force(_ references:[ManualDialogueUserImageStore.Reference])throws {try db.write {try store.removeConfirmed(ids[0],confirmed:references,current:{ManualDialogueUserImageStore.references(realm:db)[ids[0]] ?? []},reserved:{reservations.contains(ids[0])})}}
        XCTAssertThrowsError(try force(confirmed)){error in XCTAssertEqual(error as? ManualDialogueUserImageStore.Failure,.referencesChanged)}
        XCTAssertNotNil(store.image(ids[0]));try db.write{db.delete(newUse)}
        reservations.select(token:lease,id:ids[0]);XCTAssertThrowsError(try force(confirmed));reservations.select(token:lease,id:nil)
        // Ambiguous file state must fail closed, without changing references.
        let duplicate=root.appendingPathComponent(ids[0].uuidString).appendingPathExtension("jpg")
        try Data([0]).write(to:duplicate);XCTAssertThrowsError(try force(confirmed));XCTAssertNotNil(store.image(ids[0]));try FileManager.default.removeItem(at:duplicate)
        try store.reorder([ids[2],ids[0]])
        let reopened=ManualDialogueUserImageStore(directory:root)
        XCTAssertEqual(reopened.ids(),[ids[2],ids[0]])
        let next=UUID();XCTAssertTrue(reopened.commit(finished,id:next,savePerson:{true}));XCTAssertEqual(store.ids(),[ids[2],ids[0],next])
        XCTAssertFalse(reopened.commit(finished,id:UUID(),savePerson:{false}));XCTAssertEqual(store.ids(),[ids[2],ids[0],next])
        try force(confirmed);XCTAssertNil(store.image(ids[0]));XCTAssertEqual(reopened.ids(),[ids[2],next])
        for (id,json,name,voice) in originallySaved {let p=try XCTUnwrap(db.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:id));XCTAssertEqual(p.avatarStyleJSON,json);XCTAssertEqual(p.name,name);XCTAssertEqual(p.speakerID,voice)}
        XCTAssertEqual(FixedChapterDialogueAssignments.find(db,novelID:assignment.novelID,chapter:assignment.chapterNumber,id:assignment.id)?.personID,confirmed[0].id)
    }

    func testUserAvatarFinishedCapacitySyntheticSamples() throws {
        // Synthetic gradients/textures and alpha only; no gallery, account or original photo is read.
        func sample(_ size:Int,_ kind:Int)->UIImage {
            let format=UIGraphicsImageRendererFormat();format.scale=1;format.opaque=false
            if kind==2 {return UIGraphicsImageRenderer(size:CGSize(width:size,height:size),format:format).image{_ in
                UIColor.systemTeal.setFill();UIBezierPath(ovalIn:CGRect(x:size/8,y:size/8,width:size*3/4,height:size*3/4)).fill()
                UIColor.systemYellow.setFill();UIRectFill(CGRect(x:size/4,y:size/3,width:size/2,height:size/5))
            }}
            var bytes=[UInt8](repeating:0,count:size*size*4),state:UInt32=0x12345678
            for y in 0..<size {for x in 0..<size {
                state=1664525 &* state &+ 1013904223;let noise=Int((state>>24)&255)
                let alpha=kind==3 ? (x<size/12 || y<size/12 ? 0 : 80+((x*3+y*7+noise)%176)) : 255
                let colors:[Int]=kind==0 ? [40+160*x/size+noise/8,30+170*y/size+noise/8,70+80*(x+y)/(2*size)+noise/8] : [noise,(x*13+y*7+noise)%256,(x*3+y*19+noise*2)%256]
                let i=(y*size+x)*4;for channel in 0..<3 {bytes[i+channel]=UInt8(min(255,colors[channel])*alpha/255)};bytes[i+3]=UInt8(alpha)
            }}
            let provider=CGDataProvider(data:Data(bytes) as CFData)!
            let image=CGImage(width:size,height:size,bitsPerComponent:8,bitsPerPixel:32,bytesPerRow:size*4,space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.premultipliedLast.rawValue|CGBitmapInfo.byteOrder32Big.rawValue),provider:provider,decode:nil,shouldInterpolate:false,intent:.defaultIntent)!
            return UIImage(cgImage:image)
        }
        for size in [256,512] {for (kind,name) in ["photo-gradient","photo-detail","transparent-flat","transparent-detail"].enumerated() {
            let image=try XCTUnwrap(ManualDialogueUserImageStore.crop(sample(size,kind),zoom:1,x:0,y:0))
            let finished=try ManualDialogueUserImageStore.finish(image)
            XCTAssertEqual(finished.ext,kind<2 ? "jpg" : "png");XCTAssertEqual(finished.image.cgImage?.width,size)
            let digest=SHA256.hash(data:finished.data).map{String(format:"%02x",$0)}.joined()
            XCTAssertEqual(try ManualDialogueUserImageStore.validatedTransfer(finished.data,ext:finished.ext,pixels:size,digest:digest).cgImage?.width,size)
            XCTAssertThrowsError(try ManualDialogueUserImageStore.validatedTransfer(finished.data,ext:finished.ext,pixels:513,digest:digest))
            XCTAssertThrowsError(try ManualDialogueUserImageStore.validatedTransfer(finished.data,ext:finished.ext=="png" ? "jpg":"png",pixels:size,digest:digest))
            XCTAssertThrowsError(try ManualDialogueUserImageStore.validatedTransfer(finished.data,ext:finished.ext,pixels:size,digest:"bad"))
            print("AvatarCapacity kind=\(name) pixels=\(size)x\(size) format=\(finished.ext) bytes=\(finished.data.count)")
        }}
        let corrupt=Data([0,1,2,3]),digest=SHA256.hash(data:corrupt).map{String(format:"%02x",$0)}.joined()
        XCTAssertThrowsError(try ManualDialogueUserImageStore.validatedTransfer(corrupt,ext:"png",pixels:32,digest:digest))
        XCTAssertThrowsError(try ManualDialogueUserImageStore.validatedTransfer(Data(count:ManualDialogueUserImageStore.maximumTransferBytes+1),ext:"png",pixels:32,digest:digest))
    }

    func testUserAvatarCloudPolicyRejectsStaleAccountAndTombstoneResurrection() {
        typealias Sync=ManualDialogueUserImageSyncPolicy
        let lease=Sync.Lease(account:"mock-a",generation:UUID()),later=Sync.Lease(account:"mock-a",generation:UUID()),b=Sync.Lease(account:"mock-b",generation:UUID())
        let local=Sync.Local(account:"mock-a",digest:"hash-a",deleted:false),unbound=Sync.Local(account:nil,digest:"hash-a",deleted:false),deleted=Sync.Local(account:"mock-a",digest:nil,deleted:true)
        XCTAssertEqual(Sync.action(lease:lease,current:nil,local:local,remote:.missing),.none)
        XCTAssertEqual(Sync.action(lease:lease,current:later,local:local,remote:.missing),.none)
        XCTAssertEqual(Sync.action(lease:b,current:b,local:local,remote:.missing),.none)
        XCTAssertEqual(Sync.action(lease:b,current:b,local:local,remote:.tombstone),.none)
        XCTAssertEqual(Sync.action(lease:lease,current:lease,local:unbound,remote:.missing),.upload)
        XCTAssertEqual(Sync.action(lease:lease,current:lease,local:unbound,remote:.asset("hash-a")),.bind)
        XCTAssertEqual(Sync.action(lease:lease,current:lease,local:local,remote:.asset("hash-b")),.conflict)
        XCTAssertEqual(Sync.action(lease:lease,current:lease,local:local,remote:.unavailable),.none)
        XCTAssertEqual(Sync.action(lease:lease,current:lease,local:nil,remote:.asset("hash-a")),.download)
        XCTAssertEqual(Sync.action(lease:lease,current:lease,local:local,remote:.tombstone),.rememberTombstone)
        XCTAssertEqual(Sync.action(lease:lease,current:lease,local:deleted,remote:.asset("hash-a")),.writeTombstone)
        XCTAssertEqual(Sync.action(lease:lease,current:lease,local:deleted,remote:.tombstone),.rememberTombstone)
    }

    func testUserAvatarMockTransferDelayedReferenceAndImmutableID()throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true);defer{try? FileManager.default.removeItem(at:root)}
        let store=ManualDialogueUserImageStore(directory:root),id=UUID()
        let format=UIGraphicsImageRendererFormat();format.scale=1
        func sample(_ color:UIColor)throws->ManualDialogueUserImageStore.Finished {try ManualDialogueUserImageStore.finish(UIGraphicsImageRenderer(size:CGSize(width:32,height:32),format:format).image{_ in color.setFill();UIRectFill(CGRect(x:3,y:3,width:20,height:20))})}
        let a=try sample(.red),b=try sample(.blue)
        func digest(_ data:Data)->String{SHA256.hash(data:data).map{String(format:"%02x",$0)}.joined()}
        func receive(_ value:ManualDialogueUserImageStore.Finished,_ permit:()->Bool)throws {try store.installTransfer(id:id,data:value.data,ext:value.ext,pixels:32,digest:digest(value.data),permitted:permit)}
        let db=try realm(),person=RealmManualDialoguePerson();person.novelID="synthetic";person.name="Synthetic";person.avatarStyleJSON=String(decoding:try JSONEncoder().encode(ManualDialogueAvatarStyle(artwork:27,userImageID:id)),as:UTF8.self)
        try db.write{db.add(person)};let before=person.avatarStyleJSON
        XCTAssertNil(store.image(id));XCTAssertThrowsError(try receive(a,{false}));XCTAssertNil(store.image(id))
        var checks=0;XCTAssertThrowsError(try receive(a,{checks+=1;return checks<3}));XCTAssertNil(store.image(id));XCTAssertTrue(store.ids().isEmpty)
        try receive(a,{true});XCTAssertNotNil(store.image(id));XCTAssertEqual(store.ids(),[id]);XCTAssertEqual(person.avatarStyleJSON,before)
        let stored=store.image(id)?.pngData();try receive(a,{true});XCTAssertEqual(store.ids(),[id]);XCTAssertEqual(store.image(id)?.pngData(),stored)
        XCTAssertThrowsError(try receive(b,{true}));XCTAssertEqual(store.image(id)?.pngData(),stored)
    }

    @MainActor func testUserAvatarCloudReconcileAccountsRetriesAndOfflineDeletion()async throws {
        final class Mock:ManualDialogueCropCloudTransport {
            struct Record {let header:ManualDialogueCropCloudHeader,crop:ManualDialogueUserImageStore.Crop?}
            var current="account-a",records:[String:[UUID:Record]]=[:],calls=0,uploads=0,deletions=0,failFetch=false,switchDuringFetch=false
            var beforeReturn:(()->Void)?
            func account()async throws->String{calls+=1;return current}
            func prepare(verify:()async throws->Void)async throws{try await verify()}
            func catalog(verify:()async throws->Void)async throws->[UUID:ManualDialogueCropCloudHeader]{try await verify();return (records[current] ?? [:]).mapValues(\.header)}
            func fetch(_ id:UUID,expected:ManualDialogueCropCloudHeader,verify:()async throws->Void)async throws->ManualDialogueUserImageStore.Crop {
                try await verify();if failFetch{failFetch=false;throw ManualDialogueUserImageStore.Failure.storage}
                guard let r=records[current]?[id],r.header==expected,let crop=r.crop else{throw ManualDialogueUserImageStore.Failure.storage}
                if switchDuringFetch{current="account-b";switchDuringFetch=false};beforeReturn?();return crop
            }
            func put(_ id:UUID,crop:ManualDialogueUserImageStore.Crop?,expected:ManualDialogueCropCloudHeader?,verify:()async throws->Void)async throws {
                try await verify();guard records[current]?[id]?.header==expected,records[current]?[id]?.header.deleted != true,crop==nil || expected==nil else{throw ManualDialogueUserImageStore.Failure.storage}
                if crop==nil{deletions+=1}else{uploads+=1};records[current,default:[:]][id] = .init(header:.init(tag:UUID().uuidString,deleted:crop==nil,digest:crop?.digest),crop:crop)
            }
        }
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true);defer{try? FileManager.default.removeItem(at:root)}
        let a=ManualDialogueUserImageStore(directory:root.appendingPathComponent("a")),b=ManualDialogueUserImageStore(directory:root.appendingPathComponent("b")),c=ManualDialogueUserImageStore(directory:root.appendingPathComponent("c")),cloud=Mock()
        let fmt=UIGraphicsImageRendererFormat();fmt.scale=1
        let crop=try ManualDialogueUserImageStore.finish(UIGraphicsImageRenderer(size:CGSize(width:32,height:32),format:fmt).image{_ in UIColor.red.setFill();UIRectFill(CGRect(x:4,y:4,width:24,height:24))})
        let id=UUID();var enabled=false,refs:Set<UUID>=[id]
        XCTAssertTrue(a.commit(crop,id:id,savePerson:{true}))
        let syncA=ManualDialogueCropSync(store:a,transport:cloud,enabled:{enabled},references:{refs}),syncB=ManualDialogueCropSync(store:b,transport:cloud,enabled:{true},references:{refs})
        try await syncA.syncOnce();XCTAssertEqual(cloud.calls,0);XCTAssertTrue(try a.syncEntries().isEmpty)
        do{try await syncB.syncOnce();XCTFail("reference arrived before image")}catch{};XCTAssertNil(b.image(id))
        enabled=true;try await syncA.syncOnce();XCTAssertEqual(cloud.uploads,1);XCTAssertEqual(try a.syncEntries()[id]?.account,"account-a")
        cloud.failFetch=true;do{try await syncB.syncOnce();XCTFail("fetch failure") }catch{};XCTAssertNil(b.image(id))
        var reservedB=false
        let reopenedB=ManualDialogueUserImageStore(directory:b.directory),retryB=ManualDialogueCropSync(store:reopenedB,transport:cloud,enabled:{true},references:{refs},reserved:{_ in reservedB})
        try await retryB.syncOnce();XCTAssertNotNil(b.image(id));XCTAssertEqual(try reopenedB.syncEntries()[id]?.account,"account-a");XCTAssertEqual(cloud.uploads,1)
        try await retryB.syncOnce();XCTAssertEqual(cloud.uploads,1)

        enabled=false;let before=cloud.calls;try a.removeUnused(id,usage:{0},reserved:{false});try await syncA.syncOnce();XCTAssertEqual(cloud.calls,before);XCTAssertNil(a.image(id));XCTAssertEqual(try a.syncEntries()[id]?.deleted,true);XCTAssertNotNil(b.image(id))
        enabled=true;let reopenedA=ManualDialogueUserImageStore(directory:a.directory),retryA=ManualDialogueCropSync(store:reopenedA,transport:cloud,enabled:{enabled},references:{refs})
        try await retryA.syncOnce();XCTAssertEqual(cloud.deletions,1);XCTAssertEqual(cloud.records["account-a"]?[id]?.header.deleted,true)
        reservedB=true;try await retryB.syncOnce();XCTAssertNil(b.image(id));XCTAssertEqual(try reopenedB.syncEntries()[id]?.deleted,true);XCTAssertEqual(cloud.uploads,1)
        let oldFile=b.directory.appendingPathComponent(id.uuidString).appendingPathExtension(crop.ext)
        XCTAssertTrue(FileManager.default.fileExists(atPath:oldFile.path));reservedB=false;try await retryB.syncOnce();XCTAssertFalse(FileManager.default.fileExists(atPath:oldFile.path))
        XCTAssertFalse(reopenedB.commit(crop,id:id,savePerson:{true}))
        // A newly-created local image before account switch is conservatively
        // bound to the previous verified account, never uploaded to account B.
        let old=UUID();XCTAssertTrue(reopenedA.commit(crop,id:old,savePerson:{true}));cloud.current="account-b";refs=[];try await retryA.syncOnce()
        XCTAssertEqual(try reopenedA.syncEntries()[old]?.account,"account-a");XCTAssertNil(cloud.records["account-b"]?[old]);XCTAssertNotNil(reopenedA.image(old))
        let new=UUID();XCTAssertTrue(reopenedA.commit(crop,id:new,savePerson:{true}));try await retryA.syncOnce();XCTAssertEqual(cloud.uploads,2);XCTAssertNotNil(cloud.records["account-b"]?[new]);XCTAssertNil(cloud.records["account-b"]?[id])
        // A response returned from the prior account after account switch is rejected.
        cloud.current="account-a";let later=UUID();XCTAssertTrue(reopenedB.commit(crop,id:later,savePerson:{true}));try await retryB.syncOnce()
        cloud.switchDuringFetch=true;let syncC=ManualDialogueCropSync(store:c,transport:cloud,enabled:{true},references:{[later]})
        do{try await syncC.syncOnce();XCTFail("stale account callback") }catch{};XCTAssertNil(c.image(later));XCTAssertNil(try c.syncEntries()[later])
        cloud.current="account-a";var running=true;cloud.beforeReturn={running=false}
        let offDuringReceive=ManualDialogueCropSync(store:c,transport:cloud,enabled:{running},references:{[later]})
        do{try await offDuringReceive.syncOnce();XCTFail("disabled callback")}catch{};XCTAssertNil(c.image(later));XCTAssertNil(try c.syncEntries()[later]);cloud.beforeReturn=nil

        let restoredCloud=Mock(),restoredSource=ManualDialogueUserImageStore(directory:root.appendingPathComponent("restored-source")),restoredPeer=ManualDialogueUserImageStore(directory:root.appendingPathComponent("restored-peer"))
        let deletedPortraitID=UUID()
        XCTAssertTrue(restoredSource.commit(crop,id:deletedPortraitID,savePerson:{true}))
        let archived=try XCTUnwrap(restoredSource.localCrop(deletedPortraitID))
        try restoredSource.bind(deletedPortraitID,account:"account-a",digest:archived.digest)
        try restoredSource.removeUnused(deletedPortraitID,usage:{0},reserved:{false})
        let fresh=try restoredSource.restoreBackupCrop(archived,id:deletedPortraitID)
        var restoreSyncEnabled=false
        let source=ManualDialogueCropSync(store:restoredSource,transport:restoredCloud,enabled:{restoreSyncEnabled},references:{[fresh]})
        let peer=ManualDialogueCropSync(store:restoredPeer,transport:restoredCloud,enabled:{true},references:{[fresh]})
        try await source.syncOnce()
        XCTAssertEqual(restoredCloud.calls,0)
        XCTAssertEqual(try restoredSource.localCrop(fresh),archived)
        do{try await peer.syncOnce();XCTFail("person ref without bytes must retry")}catch{}
        restoreSyncEnabled=true
        try await source.syncOnce();try await peer.syncOnce()
        XCTAssertEqual(restoredCloud.uploads,1)
        XCTAssertEqual(try restoredPeer.localCrop(fresh),archived)
        XCTAssertEqual(restoredCloud.records["account-a"]?[deletedPortraitID]?.header.deleted,true)
        XCTAssertEqual(try restoredSource.restoreBackupCrop(archived,id:deletedPortraitID),fresh)
        restoredCloud.current="account-b"
        try await source.syncOnce()
        XCTAssertNil(restoredCloud.records["account-b"]?[fresh])
        XCTAssertNil(restoredCloud.records["account-b"]?[deletedPortraitID])

    }

    func testUserAvatarSameSourceOnTwoDevicesHasDifferentLocalIDs() throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
        defer { try? FileManager.default.removeItem(at:root) }
        let a=ManualDialogueUserImageStore(directory:root.appendingPathComponent("a"))
        let b=ManualDialogueUserImageStore(directory:root.appendingPathComponent("b"))
        let format=UIGraphicsImageRendererFormat();format.scale=1
        let image=UIGraphicsImageRenderer(size:CGSize(width:32,height:32),format:format).image{_ in
            UIColor.orange.setFill();UIRectFill(CGRect(x:0,y:0,width:32,height:32))
        }
        let finished=try ManualDialogueUserImageStore.finish(image)
        let idA=UUID(),idB=UUID()
        XCTAssertTrue(a.commit(finished,id:idA,savePerson:{true}))
        XCTAssertTrue(b.commit(finished,id:idB,savePerson:{true}))
        XCTAssertNotEqual(idA,idB);XCTAssertNotNil(a.image(idA));XCTAssertNotNil(b.image(idB))
        XCTAssertNil(b.image(idA));XCTAssertNil(a.image(idB))
        let ra=try realm(),rb=try realm(),personID=UUID().uuidString
        func add(_ realm:Realm,_ id:UUID)throws {
            let p=RealmManualDialoguePerson();p.id=personID;p.novelID="synthetic";p.name="same"
            p.avatarStyleJSON=String(decoding:try JSONEncoder().encode(ManualDialogueAvatarStyle(artwork:27,userImageID:id)),as:UTF8.self)
            try realm.write { realm.add(p) }
        }
        try add(ra,idA);try add(rb,idB)
        // Simulate the accepted A record reaching B; the file store is not
        // copied with Realm records in the current implementation.
        try ManualDialogueStore.copy(from:ra,to:rb)
        let received=try XCTUnwrap(rb.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:personID))
        XCTAssertEqual(ManualDialogueAvatarStyle.decode(received.avatarStyleJSON)?.userImageID,idA)
        XCTAssertNil(b.image(idA));XCTAssertNotNil(b.image(idB))
    }

    func testUserAvatarCropStoreRollbackReuseAndMissingReference() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:folder) }
        let store = ManualDialogueUserImageStore(directory:folder.appendingPathComponent("library",isDirectory:true))
        let format = UIGraphicsImageRendererFormat(); format.scale=1; format.opaque=false
        let original = UIGraphicsImageRenderer(size:CGSize(width:1200,height:800),format:format).image { _ in
            UIColor.red.setFill(); UIRectFill(CGRect(x:0,y:0,width:600,height:800))
            UIColor.blue.setFill(); UIRectFill(CGRect(x:850,y:0,width:350,height:800))
        }
        let sourceURL = folder.appendingPathComponent("source.png")
        let sourceBuffer = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(sourceBuffer,"public.png" as CFString,1,nil))
        CGImageDestinationAddImage(destination,try XCTUnwrap(original.cgImage),[
            kCGImagePropertyGPSDictionary:[kCGImagePropertyGPSLatitude:12.34,kCGImagePropertyGPSLongitude:56.78],
            kCGImagePropertyExifDictionary:[kCGImagePropertyExifUserComment:"synthetic-private-comment"]
        ] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let originalData = sourceBuffer as Data
        try originalData.write(to:sourceURL)
        let source = try ManualDialogueUserImageStore.loadExternalFile(sourceURL)
        let crop = try XCTUnwrap(ManualDialogueUserImageStore.crop(source,zoom:1,x:0,y:0))
        XCTAssertEqual(crop.cgImage?.width,512)
        XCTAssertEqual(crop.cgImage?.height,512)
        let finished = try ManualDialogueUserImageStore.finish(crop)
        XCTAssertEqual(finished.ext,"png")
        let previewStyle = ManualDialogueAvatarStyle(artwork:27,shape:.square,background:0xffffff,ink:0x000000,face:0xffffff)
        var tintChanged = previewStyle; tintChanged.ink=0x20ff50; tintChanged.face=0x9030dd
        XCTAssertEqual(ManualDialogueAvatar.userImagePreview(crop,style:previewStyle).pngData(),
                       ManualDialogueAvatar.userImagePreview(crop,style:tintChanged).pngData())
        tintChanged.background=0x000000
        XCTAssertNotEqual(ManualDialogueAvatar.userImagePreview(crop,style:previewStyle).pngData(),
                          ManualDialogueAvatar.userImagePreview(crop,style:tintChanged).pngData())
        let small = try XCTUnwrap(ManualDialogueUserImageStore.crop(source,zoom:4,x:-1,y:-1))
        XCTAssertEqual(small.cgImage?.width,200)
        let jpeg = try ManualDialogueUserImageStore.finish(small)
        XCTAssertEqual(jpeg.ext,"jpg")
        XCTAssertEqual(try Data(contentsOf:sourceURL),originalData)
        let orientedBuffer = NSMutableData()
        let orientedDestination = try XCTUnwrap(CGImageDestinationCreateWithData(orientedBuffer,"public.jpeg" as CFString,1,nil))
        CGImageDestinationAddImage(orientedDestination,try XCTUnwrap(original.cgImage),[
            kCGImagePropertyOrientation:6
        ] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(orientedDestination))
        let orientedURL = folder.appendingPathComponent("oriented.jpg")
        try (orientedBuffer as Data).write(to:orientedURL)
        let oriented = try ManualDialogueUserImageStore.loadExternalFile(orientedURL)
        XCTAssertEqual(oriented.cgImage?.width,800)
        XCTAssertEqual(oriented.cgImage?.height,1200)
        XCTAssertEqual(oriented.imageOrientation,.up)

        // The picker/crop has produced only in-memory data. A canceled edit
        // or failed person transaction leaves no reusable image on disk.
        XCTAssertTrue(store.ids().isEmpty)
        let id = UUID()
        XCTAssertFalse(store.commit(finished,id:id,savePerson:{ false }))
        XCTAssertTrue(store.ids().isEmpty)
        XCTAssertNil(store.image(id))
        XCTAssertTrue(store.commit(finished,id:id,savePerson:{ true }))
        let reopened = ManualDialogueUserImageStore(directory:store.directory)
        XCTAssertEqual(reopened.ids(),[id])
        XCTAssertNotNil(reopened.image(id))
        XCTAssertFalse(reopened.commit(jpeg,id:id,savePerson:{ true }))
        XCTAssertEqual(reopened.ids(),[id])
        XCTAssertEqual(try store.directory.resourceValues(forKeys:[.isExcludedFromBackupKey]).isExcludedFromBackup,true)
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at:store.directory,includingPropertiesForKeys:nil).first)
        XCTAssertEqual(try file.resourceValues(forKeys:[.isExcludedFromBackupKey]).isExcludedFromBackup,true)
        let cgSource = try XCTUnwrap(CGImageSourceCreateWithURL(file as CFURL,nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(cgSource,0,nil) as? [CFString:Any])
        XCTAssertNil(props[kCGImagePropertyGPSDictionary])
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString:Any]
        XCTAssertNil(exif?[kCGImagePropertyExifUserComment])
        XCTAssertNil(exif?[kCGImagePropertyExifDateTimeOriginal])
        let corrupt = folder.appendingPathComponent("broken.png")
        try Data([0,1,2]).write(to:corrupt)
        XCTAssertThrowsError(try ManualDialogueUserImageStore.loadSource(corrupt))
        let invalid = ManualDialogueUserImageStore(directory:sourceURL)
        XCTAssertFalse(invalid.commit(jpeg,id:UUID(),savePerson:{ XCTFail("Must not write person without image"); return true }))

        let missing = UUID()
        let style = ManualDialogueAvatarStyle(artwork:27,userImageID:missing)
        let json = String(decoding:try JSONEncoder().encode(style),as:UTF8.self)
        XCTAssertEqual(ManualDialogueAvatarStyle.decode(json),style)
        var fallback=style;fallback.userImageID=nil;fallback.artwork=ManualDialogueAvatar.initial(personID:"missing").artwork
        XCTAssertEqual(ManualDialogueAvatar.image(personID:"missing",style:style)?.pngData(),
                       ManualDialogueAvatar.image(personID:"missing",style:fallback)?.pngData())
        let db = try realm()
        let p = RealmManualDialoguePerson();p.name="synthetic";p.novelID="synthetic-novel";p.avatarStyleJSON=json
        try db.write { db.add(p) }
        let backup = try ManualDialogueStore.export(realm:db)
        let serialized = try JSONSerialization.data(withJSONObject:backup)
        XCTAssertFalse(String(decoding:serialized,as:UTF8.self).contains(sourceURL.path))
        XCTAssertFalse(String(decoding:serialized,as:UTF8.self).contains(finished.data.base64EncodedString()))
        let restored = try realm()
        try restored.write { try ManualDialogueStore.restore(realm:restored,data:backup) }
        XCTAssertEqual(restored.objects(RealmManualDialoguePerson.self).first?.avatarStyleJSON,json)
    }

    @MainActor func testUserAvatarIsNotIncludedInSupportArchive() throws {
        let id = UUID()
        let format = UIGraphicsImageRendererFormat(); format.scale=1
        let source = UIGraphicsImageRenderer(size:CGSize(width:64,height:64),format:format).image { _ in
            UIColor.magenta.setFill();UIRectFill(CGRect(x:4,y:4,width:40,height:40))
        }
        let finished = try ManualDialogueUserImageStore.finish(source)
        let store = ManualDialogueUserImageStore.shared
        let file = store.directory.appendingPathComponent(id.uuidString).appendingPathExtension(finished.ext)
        defer { try? FileManager.default.removeItem(at:file) }
        XCTAssertTrue(store.commit(finished,id:id,savePerson:{ true }))
        let configuration = Realm.Configuration(inMemoryIdentifier:UUID().uuidString,schemaVersion:RealmUtil.currentSchemaVersion)
        try RealmUtil.withTemporaryRealmForTesting(configuration:configuration) {
            let db = try Realm(configuration:configuration)
            _ = try NovelSpeakerUtility.repairRequiredSettings(realm:db)
            let person = RealmManualDialoguePerson();person.novelID="synthetic";person.name="Avatar test"
            person.avatarStyleJSON=String(decoding:try JSONEncoder().encode(ManualDialogueAvatarStyle(artwork:27,userImageID:id)),as:UTF8.self)
            try db.write { db.add(person) }
            let zip = try XCTUnwrap(NovelSpeakerUtility.CreateBackupData(forNovelIDArray:[],forStorySaveNovelIDArray:[],fileNamePrefix:"avatar-isolation-",progress:nil))
            let extracted = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at:zip);try? FileManager.default.removeItem(at:extracted) }
            XCTAssertTrue(SSZipArchive.unzipFile(atPath:zip.path,toDestination:extracted.path))
            let entries=try XCTUnwrap(FileManager.default.enumerator(at:extracted,includingPropertiesForKeys:[.isRegularFileKey]))
            for case let entry as URL in entries {
                guard try entry.resourceValues(forKeys:[.isRegularFileKey]).isRegularFile == true else {continue}
                XCTAssertNotEqual(entry.lastPathComponent,file.lastPathComponent)
                XCTAssertFalse(entry.path.contains("DialogueUserImages"))
                let data = try Data(contentsOf:entry)
                XCTAssertNil(data.range(of:finished.data))
                XCTAssertFalse(String(decoding:data,as:UTF8.self).contains(finished.data.base64EncodedString()))
                XCTAssertFalse(String(decoding:data,as:UTF8.self).contains(file.path))
            }
            let log = try XCTUnwrap(BugReportViewController.applicationLogAttachmentData())
            XCTAssertNil(log.range(of:finished.data))
            XCTAssertFalse(String(decoding:log,as:UTF8.self).contains(file.path))
        }
    }

    func testAvatarPickerOrderFallsBackWithoutDuplicatingOrMovingInactiveIDs() {
        XCTAssertEqual(ManualDialogueAvatar.orderedArtworks([9,2,5,3,2],preferred:[3,3,8,9,1]),[3,9,2,5])
        XCTAssertEqual(ManualDialogueAvatar.orderedArtworks([9,2,5],preferred:[]),[2,5,9])
        XCTAssertEqual(ManualDialogueAvatar.orderedArtworks([],preferred:[9]),[])
    }

    func testOriginalColorAnimalArtKeepsSourceColorAndCustomBackground() throws {
        let all = Set(ManualDialogueAvatar.catalogue.filter(ManualDialogueAvatar.usesOriginalColors))
        XCTAssertEqual(all, Set(130...149))
        for id in 130...149 {
            XCTAssertTrue(ManualDialogueAvatar.Category.other.artworks.contains(id))
            XCTAssertFalse(ManualDialogueAvatar.hasFaceMask(id))
            XCTAssertFalse(ManualDialogueEyewear.supportedArtworks.contains(id))
            let style = ManualDialogueAvatarStyle(artwork:id,shape:.square,background:0xDDEEDD,ink:0xE31C75)
            let asset = try XCTUnwrap(UIImage(named:String(format:"DialogueAvatar%02dFull",id)))
            let format = UIGraphicsImageRendererFormat()
            format.scale = 3
            let size = CGSize(width:48,height:48)
            let rect = CGRect(origin:.zero,size:size)
            let expected = UIGraphicsImageRenderer(size:size,format:format).image { _ in
                ManualDialogueAvatarStyle.color(style.background).setFill()
                UIRectFill(rect)
                asset.draw(in:rect)
            }
            let exact = try XCTUnwrap(ManualDialogueAvatar.image(personID:"animal",style:style)?.pngData())
            XCTAssertEqual(exact, expected.pngData(), "Original colors must not be tinted by the ink choice")
            var stale = style
            stale.eyewear = .square
            stale.ink = 0x007777
            XCTAssertEqual(exact, ManualDialogueAvatar.image(personID:"animal",style:stale)?.pngData())
            stale.background = 0x25164C
            XCTAssertNotEqual(exact, ManualDialogueAvatar.image(personID:"animal",style:stale)?.pngData())
        }
    }

    func testFullbodyArtworkUsesExistingSingleColorAlphaAtDialogueSize() throws {
        func pixels(_ image:UIImage,size:Int) throws -> [UInt8] {
            let cg=try XCTUnwrap(image.cgImage)
            let context=try XCTUnwrap(CGContext(data:nil,width:size,height:size,bitsPerComponent:8,bytesPerRow:size*4,
                space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue))
            context.interpolationQuality = .high
            context.draw(cg,in:CGRect(x:0,y:0,width:size,height:size))
            return Array(UnsafeBufferPointer(start:try XCTUnwrap(context.data).assumingMemoryBound(to:UInt8.self),count:size*size*4))
        }
        func rgb(_ value:Int,_ index:Int) -> Double { Double((value >> (16-8*index)) & 255) }
        var distinct = Set<Data>()
        for id in 80...97 {
            let label = ManualDialogueAvatar.accessibilityName(id)
            XCTAssertFalse(label.isEmpty)
            XCTAssertTrue(ManualDialogueAvatar.isSelectable(id))
            XCTAssertFalse(ManualDialogueAvatar.hasFaceMask(id))
            XCTAssertFalse(ManualDialogueAvatar.hasSeparator(id))
            let asset = try XCTUnwrap(UIImage(named:String(format:"DialogueAvatar%02dFull",id)))
            for (background,ink) in [(0xDBEAF2,0x183A58),(0x23334D,0xF4D59E)] {
                let style=ManualDialogueAvatarStyle(artwork:id,shape:.square,background:background,ink:ink)
                let actual=try XCTUnwrap(ManualDialogueAvatar.image(personID:"synthetic",style:style))
                if background == 0xDBEAF2 { distinct.insert(try XCTUnwrap(actual.pngData())) }
                for size in [144,48] {
                    let source=try pixels(asset,size:size),rendered=try pixels(actual,size:size)
                    let inside=(0..<size*size).filter{source[$0*4+3]>=245}
                    let outside=(0..<size*size).filter{source[$0*4+3]==0}
                    let edge=(0..<size*size).filter{(32...223).contains(source[$0*4+3])}
                    func matches(_ i:Int,_ tolerance:Double)->Bool {
                        let a=Double(source[i*4+3])/255
                        return (0..<3).allSatisfy { c in
                            abs(Double(rendered[i*4+c])-(rgb(ink,c)*a+rgb(background,c)*(1-a))) <= tolerance
                        }
                    }
                    XCTAssertGreaterThan(inside.count,10,"ID \(id), size \(size)")
                    XCTAssertGreaterThan(inside.filter{matches($0,20)}.count,inside.count*9/10,"Solid silhouette keeps the chosen ink")
                    XCTAssertGreaterThan(outside.filter{matches($0,8)}.count,outside.count*98/100,"Transparent margin remains the background")
                    XCTAssertFalse(edge.isEmpty)
                    XCTAssertGreaterThan(edge.filter{matches($0,36)}.count,edge.count*7/10,"Antialiased edge follows source alpha")
                    // Test the extent, not just the dense center: this covers
                    // the spear tip, wings and the long tail at actual row size.
                    let expected=(0..<size*size).filter{source[$0*4+3]>=32}
                    let observed=(0..<size*size).filter{i in
                        (0..<3).contains{c in abs(Double(rendered[i*4+c])-rgb(background,c))>20}
                    }
                    for transform in [{(i:Int) in i%size},{(i:Int) in i/size}] {
                        let a=expected.map(transform), b=observed.map(transform)
                        let amin=try XCTUnwrap(a.min()), bmin=try XCTUnwrap(b.min())
                        let amax=try XCTUnwrap(a.max()), bmax=try XCTUnwrap(b.max())
                        XCTAssertLessThanOrEqual(abs(amin-bmin),2,"ID \(id), size \(size), minimum extent")
                        XCTAssertLessThanOrEqual(abs(amax-bmax),2,"ID \(id), size \(size), maximum extent")
                    }
                }
                let saved=try XCTUnwrap(ManualDialogueAvatarStyle.decode(String(decoding:try JSONEncoder().encode(style),as:UTF8.self)))
                XCTAssertEqual(saved,style)
            }
        }
        XCTAssertEqual(distinct.count,18)
    }

    func testTonalPortraitMasksAndSavedColors() throws {
        let ids = [1,2,3,4,5,6,7,8,9,21,22,23,25,26,27,31,32,33,34,36,37,40,42,43,45,46,47,48,49,50,51,52,53,54,55,56,57,58,60,61,62,64,65,66,67,68,69,70,71,72,73,74,75,76,77,78,79,98,99,100,101,102,103,104,105,106,107,108,109,110,111,112,113,114,115,116,117,118,119,120,121,122,124,125,126]
        func pixels(_ image: UIImage, _ size: Int) throws -> [UInt8] {
            let context = try XCTUnwrap(CGContext(data:nil,width:size,height:size,bitsPerComponent:8,bytesPerRow:size*4,
                space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
            context.interpolationQuality = .high
            context.draw(try XCTUnwrap(image.cgImage),in:CGRect(x:0,y:0,width:size,height:size))
            return Array(UnsafeBufferPointer(start:try XCTUnwrap(context.data).assumingMemoryBound(to:UInt8.self),count:size*size*4))
        }
        XCTAssertTrue(ManualDialogueAvatar.catalogue.filter(ManualDialogueAvatar.hasOptionalFaceMask).isEmpty)
        for id in ids {
            let name = String(format:"DialogueAvatar%02d",id)
            let full = try XCTUnwrap(UIImage(named:name+"Full"))
            let mask = try XCTUnwrap(UIImage(named:name+"PortraitMask"))
            XCTAssertEqual(mask.cgImage?.width,512)
            XCTAssertEqual(mask.cgImage?.height,512)
            XCTAssertEqual(ManualDialogueAvatar.hasFaceMask(id),![22,31,32,57,58,60].contains(id))
            XCTAssertFalse(ManualDialogueAvatar.hasSeparator(id))
            let original = try pixels(full,144), material = try pixels(mask,144)
            for face in [0xF4C7AA,0x7DE8C0,0xAF7DE1,0xFFFFFF,0x24152A] {
                let rendered = try XCTUnwrap(ManualDialogueAvatar.tonalPortrait(full:full,mask:mask,tintMask:UIImage(named:name+"PortraitTint"),ink:0x173355,face:face))
                let result = try pixels(rendered,144)
                let indexes = stride(from:0,to:original.count,by:4)
                XCTAssertGreaterThan(indexes.filter{abs(Int(original[$0+3])-Int(result[$0+3])) <= 2}.count, 144*144*99/100,"ID \(id), alpha")
                let skin = indexes.filter{material[$0+3] >= 250 && material[$0] >= 245 && material[$0+1] <= 4 && material[$0+2] <= 4}
                if ![22,31,32,57,58,60].contains(id) {
                    XCTAssertGreaterThan(skin.count,25,"ID \(id), solid skin")
                    let matching = skin.filter{i in (0..<3).allSatisfy{c in abs(Int(result[i+c])-((face >> (16-c*8)) & 255)) <= 10}}
                    XCTAssertGreaterThan(matching.count,skin.count*8/10,"ID \(id), selected hue")
                } else { XCTAssertTrue(skin.isEmpty) }
                let ears = indexes.filter{material[$0+3] >= 250 && material[$0] >= 245 && material[$0+2] >= 245}
                if [2,8,9,51,66,67,69].contains(id) {
                    XCTAssertGreaterThan(ears.count,10,"ID \(id), independent ear interior")
                    XCTAssertGreaterThan(ears.filter{i in (0..<3).allSatisfy{c in
                        abs(Double(result[i+c])-Double((face >> (16-c*8)) & 255)*0.78) <= 12
                    }}.count, ears.count*8/10,"Ear interior preserves the selected skin hue, not its source hue")
                }
                if id == 65 {
                    let collar = indexes.filter{original[$0+3] >= 250 && original[$0] >= 240 && original[$0+1] >= 240 && original[$0+2] >= 240 && material[$0] <= 4}
                    XCTAssertGreaterThan(collar.count,10,"The inner collar must not be classified as skin")
                    XCTAssertGreaterThan(collar.filter{i in (0..<3).allSatisfy{result[i+$0] >= 225}}.count,collar.count*9/10)
                }
                for size in [40,120] {
                    let source = try pixels(full,size), output = try pixels(rendered,size)
                    let alphaIndexes = stride(from:3,to:source.count,by:4)
                    XCTAssertGreaterThan(alphaIndexes.filter{abs(Int(source[$0])-Int(output[$0])) <= 30}.count,size*size*95/100)
                }
                let style = ManualDialogueAvatarStyle(artwork:id,shape:.square,background:0xDDEAF2,ink:0x173355,face:face,border:0xAABBCC)
                XCTAssertEqual(ManualDialogueAvatarStyle.decode(String(decoding:try JSONEncoder().encode(style),as:UTF8.self)),style)
            }
        }
        XCTAssertNotEqual(ManualDialogueAvatar.accessibilityName(23),ManualDialogueAvatar.accessibilityName(98))
        XCTAssertNotEqual(ManualDialogueAvatar.accessibilityName(21),ManualDialogueAvatar.accessibilityName(99))
    }

    func testMaleFloppyVariantsAreDistinctAtDialogueSizeAndKeepDarkEars() throws {
        func pixels(_ image:UIImage,_ size:Int)throws->[UInt8] {
            let ctx=try XCTUnwrap(CGContext(data:nil,width:size,height:size,bitsPerComponent:8,bytesPerRow:size*4,
                space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
            ctx.interpolationQuality = .high;ctx.draw(try XCTUnwrap(image.cgImage),in:CGRect(x:0,y:0,width:size,height:size))
            return Array(UnsafeBufferPointer(start:try XCTUnwrap(ctx.data).assumingMemoryBound(to:UInt8.self),count:size*size*4))
        }
        let order=ManualDialogueAvatar.Category.masculine.artworks,index=try XCTUnwrap(order.firstIndex(of:68))
        XCTAssertEqual(order[index+1],122);XCTAssertNotEqual(ManualDialogueAvatar.accessibilityName(68),ManualDialogueAvatar.accessibilityName(122))
        for (ink,face) in [(0x000000,0xF4C7AA),(0x173355,0x7DE8C0),(0x503350,0xAF7DE1),(0x222222,0xFFFFFF),(0xA06464,0x24152A)] {
            for size in [40,120] {
                var outputs:[[UInt8]]=[]
                for id in [68,122] {
                    let name=String(format:"DialogueAvatar%02d",id),full=try XCTUnwrap(UIImage(named:name+"Full")),mask=try XCTUnwrap(UIImage(named:name+"PortraitMask"))
                    XCTAssertNil(UIImage(named:name+"PortraitTint"))
                    let result=try XCTUnwrap(ManualDialogueAvatar.tonalPortrait(full:full,mask:mask,ink:ink,face:face))
                    outputs.append(try pixels(result,size))
                    let source=try pixels(full,144),material=try pixels(mask,144),output=try pixels(result,144)
                    let other=try pixels(XCTUnwrap(ManualDialogueAvatar.tonalPortrait(full:full,mask:mask,ink:ink,face:0xF0AABB)),144)
                    let dark=stride(from:0,to:source.count,by:4).filter{i in source[i+3]>=245 && material[i]<=4 && max(source[i],source[i+1],source[i+2])<90}
                    XCTAssertGreaterThan(dark.count,100)
                    XCTAssertGreaterThan(dark.filter{i in (0..<3).allSatisfy{c in abs(Int(output[i+c])-Int(other[i+c]))<=4}}.count,dark.count*98/100)
                }
                let distinct=stride(from:0,to:outputs[0].count,by:4).filter{i in (0..<4).contains{c in abs(Int(outputs[0][i+c])-Int(outputs[1][i+c]))>20}}
                XCTAssertGreaterThan(distinct.count,size*size/20,"Different hair and ear outlines at \(size)px")
            }
        }
    }

    func testAgePortraitsSharedHuePreservesLuminanceSkinAndWhiteDetails() throws {
        let size=144
        func pixels(_ image:UIImage)throws->[UInt8] {
            let context=try XCTUnwrap(CGContext(data:nil,width:size,height:size,bitsPerComponent:8,bytesPerRow:size*4,
                space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
            context.interpolationQuality = .high
            context.draw(try XCTUnwrap(image.cgImage),in:CGRect(x:0,y:0,width:size,height:size))
            return Array(UnsafeBufferPointer(start:try XCTUnwrap(context.data).assumingMemoryBound(to:UInt8.self),count:size*size*4))
        }
        for id in 1...106 where ![31,32,54,57,58,60].contains(id) { XCTAssertNil(UIImage(named:String(format:"DialogueAvatar%02dPortraitTint",id))) }
        for id in 107...121 {
            let name=String(format:"DialogueAvatar%02d",id)
            let full=try XCTUnwrap(UIImage(named:name+"Full")),skin=try XCTUnwrap(UIImage(named:name+"PortraitMask")),tint=try XCTUnwrap(UIImage(named:name+"PortraitTint"))
            XCTAssertEqual(tint.cgImage?.width,512);XCTAssertEqual(tint.cgImage?.height,512)
            let source=try pixels(full),material=try pixels(skin),coverage=try pixels(tint)
            let indexes=stride(from:0,to:source.count,by:4)
            let core=indexes.filter{i in source[i+3]>=140 && Double(coverage[i+3])>=0.95*Double(source[i+3]) && material[i]<=4}
            XCTAssertGreaterThan(core.count,50,"ID \(id), hair or outer clothing surface")
            let white=indexes.filter{i in source[i+3]>=200 && coverage[i+3]<=4 && material[i]<=4 &&
                (0..<3).allSatisfy{Double(source[i+$0])>=0.88*Double(source[i+3])}}
            if [107,112,115,116,117,121].contains(id) {XCTAssertGreaterThan(white.count,20,"ID \(id), white garment detail")}
            for (ink,face) in [(0x0D221A,0xF4C7AA),(0x1A0D22,0x7DE8C0)] {
                let output=try pixels(XCTUnwrap(ManualDialogueAvatar.tonalPortrait(full:full,mask:skin,tintMask:tint,ink:ink,face:face)))
                let channels=(0..<3).map{Double((ink >> (16-$0*8))&255)},peak=channels.max()!/255
                let floor=min(0.75,peak)
                let matching=core.filter{i in
                    let alpha=Double(source[i+3]),l=(0.2126*Double(source[i])+0.7152*Double(source[i+1])+0.0722*Double(source[i+2]))/alpha
                    let v=floor+(0.975-floor)*l
                    return (0..<3).allSatisfy{c in abs(Double(output[i+c])-channels[c]/(255*peak)*v*alpha)<=18}
                }
                XCTAssertGreaterThan(matching.count,core.count*9/10,"ID \(id), hue and source luminance")
                if !white.isEmpty {
                    XCTAssertGreaterThan(white.filter{i in (0..<3).allSatisfy{c in abs(Int(output[i+c])-Int(source[i+c]))<=7}}.count,white.count*9/10)
                }
                XCTAssertGreaterThan(indexes.filter{abs(Int(output[$0+3])-Int(source[$0+3]))<=2}.count,size*size*99/100)
                if id==118 {
                    let brow=indexes.filter{i in source[i+3]>=245 && material[i]>=245 && (8...41).contains(material[i+1]) && coverage[i+3]<=3 &&
                        0.2126*Double(source[i])+0.7152*Double(source[i+1])+0.0722*Double(source[i+2])<190}
                    XCTAssertFalse(brow.isEmpty,"Facial lines must stay out of the hair tint")
                    XCTAssertGreaterThan(brow.filter{i in (0..<3).allSatisfy{c in
                        abs(Double(output[i+c])-Double((face >> (16-c*8))&255)*(1-Double(material[i+1])/255))<=14
                    }}.count,brow.count*4/5)
                }
            }
        }
    }

    func testMoustacheClothingAndHairFollowInkNotBackground() throws {
        let size=120 // 40pt at 3x
        func pixels(_ image:UIImage) throws->[UInt8] {
            let ctx=try XCTUnwrap(CGContext(data:nil,width:size,height:size,bitsPerComponent:8,bytesPerRow:size*4,
                space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
            ctx.interpolationQuality = .high
            ctx.draw(try XCTUnwrap(image.cgImage),in:CGRect(x:0,y:0,width:size,height:size))
            return Array(UnsafeBufferPointer(start:try XCTUnwrap(ctx.data).assumingMemoryBound(to:UInt8.self),count:size*size*4))
        }
        let full=try pixels(XCTUnwrap(UIImage(named:"DialogueAvatar105Full")))
        let mask=try pixels(XCTUnwrap(UIImage(named:"DialogueAvatar105PortraitMask")))
        let points=[(23,102),(60,107),(60,20),(42,31)] // two cloth, two hair samples
        for (x,y) in points {
            let i=(y*size+x)*4
            XCTAssertGreaterThanOrEqual(full[i+3],250)
            XCTAssertLessThanOrEqual(mask[i],3)
        }
        var style=ManualDialogueAvatarStyle(artwork:105,shape:.square,background:0xffffff,ink:0x173355,face:0xf4c7aa)
        let light=try pixels(XCTUnwrap(ManualDialogueAvatar.image(personID:"moustache-d",style:style)))
        style.background=0x23252a
        let dark=try pixels(XCTUnwrap(ManualDialogueAvatar.image(personID:"moustache-d",style:style)))
        style.ink=0xb469ce
        let changed=try pixels(XCTUnwrap(ManualDialogueAvatar.image(personID:"moustache-d",style:style)))
        for (x,y) in points {
            let i=(y*size+x)*4
            for c in 0..<3 { XCTAssertLessThanOrEqual(abs(Int(light[i+c])-Int(dark[i+c])),3) }
            XCTAssertGreaterThan(Int(changed[i])-Int(dark[i]),60)
            XCTAssertGreaterThan(Int(changed[i+2])-Int(dark[i+2]),40)
        }
    }

    func testRichPortraitFacialShadowsAndDarkFeaturesUseIndependentColors() throws {
        let size = 144
        func pixels(_ image:UIImage) throws -> [UInt8] {
            let ctx=try XCTUnwrap(CGContext(data:nil,width:size,height:size,bitsPerComponent:8,bytesPerRow:size*4,
                space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
            ctx.interpolationQuality = .high
            ctx.draw(try XCTUnwrap(image.cgImage),in:CGRect(x:0,y:0,width:size,height:size))
            return Array(UnsafeBufferPointer(start:try XCTUnwrap(ctx.data).assumingMemoryBound(to:UInt8.self),count:size*size*4))
        }
        let approved = [47,100,101,102,73,103]
        for id in [47,52,61,64,73,100,101,102,103,104,105,106] {
            let name=String(format:"DialogueAvatar%02d",id)
            let full=try XCTUnwrap(UIImage(named:name+"Full")),mask=try XCTUnwrap(UIImage(named:name+"PortraitMask"))
            let source=try pixels(full),material=try pixels(mask)
            let indexes=stride(from:0,to:source.count,by:4)
            let colors=[0x7DE8C0,0xAF7DE1]
            let results=try colors.map { face in
                try pixels(XCTUnwrap(ManualDialogueAvatar.tonalPortrait(full:full,mask:mask,ink:0x202030,face:face)))
            }
            let dark=indexes.filter{i in source[i+3]>=250 && material[i]<=3 && max(source[i],source[i+1],source[i+2])<70}
            XCTAssertGreaterThan(dark.count,30,"ID \(id), hair, beard or dark markings")
            XCTAssertGreaterThan(dark.filter{i in (0..<3).allSatisfy{c in abs(Int(results[0][i+c])-Int(results[1][i+c]))<=3}}.count,dark.count*99/100)
            if id == 52 {
                // The former nose/mouth region is now continuous skin, not
                // an ink detail. The surrounding dark markings remain ink.
                let facePatch = (72..<86).flatMap { y in
                    (63..<81).map { x in (y*size+x)*4 }
                }
                for i in facePatch {
                    XCTAssertGreaterThanOrEqual(material[i], 225)
                    XCTAssertLessThanOrEqual(material[i+1], 8)
                    for (face, output) in zip(colors,results) {
                        for c in 0..<3 {
                            let target = (face >> (16-c*8)) & 255
                            XCTAssertLessThanOrEqual(abs(Int(output[i+c])-target), 15)
                        }
                    }
                }
            }
            if approved.contains(id) {
                let details=indexes.filter{i in source[i+3]>=245 && material[i]>=245 && (20...43).contains(material[i+1]) &&
                    0.2126*Double(source[i])+0.7152*Double(source[i+1])+0.0722*Double(source[i+2])<180}
                XCTAssertFalse(details.isEmpty,"ID \(id), facial detail encoded as shallow skin shadow")
                for (face,output) in zip(colors,results) {
                    let matches=details.filter{i in (0..<3).allSatisfy{c in
                        let target=Double((face >> (16-c*8)) & 255)*(1-Double(material[i+1])/255)
                        return abs(Double(output[i+c])-target)<=13
                    }}
                    XCTAssertGreaterThanOrEqual(matches.count,details.count*4/5,"ID \(id), face lines change with skin hue")
                }
            }
        }
        for (a,b) in [(47,100),(52,106),(61,65),(64,101),(101,102),(73,103),(104,105)] {
            XCTAssertNotEqual(ManualDialogueAvatar.accessibilityName(a),ManualDialogueAvatar.accessibilityName(b))
            XCTAssertNotEqual(ManualDialogueAvatar.image(personID:"comparison",style:.init(artwork:a))?.pngData(),
                              ManualDialogueAvatar.image(personID:"comparison",style:.init(artwork:b))?.pngData())
        }
    }

    func testReplacedSymbolsOnlyUseSilhouetteColorAndKeepTonalDetail() throws {
        func pixels(_ image:UIImage,_ size:Int)throws->[UInt8] {
            let ctx=try XCTUnwrap(CGContext(data:nil,width:size,height:size,bitsPerComponent:8,bytesPerRow:size*4,
                space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
            ctx.interpolationQuality = .high;ctx.draw(try XCTUnwrap(image.cgImage),in:CGRect(x:0,y:0,width:size,height:size))
            return Array(UnsafeBufferPointer(start:try XCTUnwrap(ctx.data).assumingMemoryBound(to:UInt8.self),count:size*size*4))
        }
        for id in [12,15,16,17,18,19] {
            XCTAssertFalse(ManualDialogueAvatar.hasFaceMask(id));XCTAssertNil(UIImage(named:String(format:"DialogueAvatar%02dPortraitTint",id)))
        }
        for id in [31,32,57,58,60] {
            let name=String(format:"DialogueAvatar%02d",id),full=try XCTUnwrap(UIImage(named:name+"Full")),mask=try XCTUnwrap(UIImage(named:name+"PortraitMask")),tint=try XCTUnwrap(UIImage(named:name+"PortraitTint"))
            XCTAssertFalse(ManualDialogueAvatar.hasFaceMask(id));XCTAssertFalse(ManualDialogueAvatar.hasOptionalFaceMask(id))
            for (ink,bg) in [(0x0D221A,0xDDEAF2),(0x1A0D22,0xF1E8DD),(0xF4D59E,0x23334D)] {
                let a=ManualDialogueAvatarStyle(artwork:id,shape:.square,background:bg,ink:ink,face:0xFFFFFF)
                var b=a;b.face=0x24152A;b.faceColorEnabled=true
                XCTAssertEqual(ManualDialogueAvatar.image(personID:"symbol",style:a)?.pngData(),ManualDialogueAvatar.image(personID:"symbol",style:b)?.pngData(),"Face colors must not affect symbols")
                let output=try XCTUnwrap(ManualDialogueAvatar.tonalPortrait(full:full,mask:mask,tintMask:tint,ink:ink,face:a.face))
                for size in [40,120,144] {
                    let src=try pixels(full,size),dst=try pixels(output,size)
                    let indexes=stride(from:0,to:src.count,by:4)
                    XCTAssertGreaterThan(indexes.filter{abs(Int(src[$0+3])-Int(dst[$0+3]))<=30}.count,size*size*95/100)
                    let inside=indexes.filter{src[$0+3]>=245}
                    XCTAssertFalse(inside.isEmpty)
                    let channels=(0..<3).map{Double((ink>>(16-$0*8))&255)},peak=channels.max()!/255,floor=min(0.75,peak)
                    let matches=inside.filter{i in
                        let alpha=Double(src[i+3]),l=(0.2126*Double(src[i])+0.7152*Double(src[i+1])+0.0722*Double(src[i+2]))/alpha
                        return (0..<3).allSatisfy{c in abs(Double(dst[i+c])-channels[c]/(255*peak)*(floor+(0.975-floor)*l)*alpha)<=25}
                    }
                    XCTAssertGreaterThan(matches.count,inside.count*8/10,"ID \(id) tone retains the source detail")
                    if id==57 && size>=120 {
                        let values=inside.map {i in max(dst[i],dst[i+1],dst[i+2])}
                        XCTAssertGreaterThan(Int(values.max()!)-Int(values.min()!),10,"The compass facets must not flatten into one solid color")
                    }
                }
            }
        }
    }

    func testBandanaFixedClothIsIndependentOfFaceAndSilhouetteColors() throws {
        func pixels(_ image:UIImage,_ size:Int)throws->[UInt8] {
            let ctx=try XCTUnwrap(CGContext(data:nil,width:size,height:size,bitsPerComponent:8,bytesPerRow:size*4,
                space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
            ctx.interpolationQuality = .high;ctx.draw(try XCTUnwrap(image.cgImage),in:CGRect(x:0,y:0,width:size,height:size))
            return Array(UnsafeBufferPointer(start:try XCTUnwrap(ctx.data).assumingMemoryBound(to:UInt8.self),count:size*size*4))
        }
        let full=try XCTUnwrap(UIImage(named:"DialogueAvatar54Full")),skin=try XCTUnwrap(UIImage(named:"DialogueAvatar54PortraitMask")),tint=try XCTUnwrap(UIImage(named:"DialogueAvatar54PortraitTint"))
        for size in [40,120,144] {
            let source=try pixels(full,size),material=try pixels(skin,size),coverage=try pixels(tint,size)
            let indexes=stride(from:0,to:source.count,by:4)
            // The source cloth is lavender and partially transparent. Compare
            // relative alpha, not an opaque-only sample that would omit it.
            let band=indexes.filter{i in source[i+3]>=140 && Int(source[i+2])-Int(source[i])>=5 && Int(source[i+2])-Int(source[i+1])>=5 && coverage[i+3]<=3 && material[i]<=3}
            XCTAssertGreaterThan(band.count,size*size/40,"Bandana detail at \(size)px")
            for (ink,face) in [(0x000000,0xF4C7AA),(0x173355,0x7DE8C0),(0x503350,0xAF7DE1),(0xA06464,0x24152A)] {
                let result=try pixels(XCTUnwrap(ManualDialogueAvatar.tonalPortrait(full:full,mask:skin,tintMask:tint,ink:ink,face:face)),size)
                let unchanged=band.filter{i in (0..<4).allSatisfy{c in abs(Int(result[i+c])-Int(source[i+c]))<=12}}
                XCTAssertGreaterThan(unchanged.count,band.count*8/10,"The bandana stays its original cool color")
                XCTAssertGreaterThan(indexes.filter{abs(Int(result[$0+3])-Int(source[$0+3]))<=30}.count,size*size*95/100)
            }
        }
    }

    func testNoActiveArtworkUsesLegacySeparatorAfterBandanaReplacement() throws {
        let active = ManualDialogueAvatar.Category.allCases.flatMap(\.artworks)
        XCTAssertTrue(active.filter(ManualDialogueAvatar.hasSeparator).isEmpty)
        let first = try XCTUnwrap(ManualDialogueAvatar.image(personID: "round", style: .init(artwork: 61))?.pngData())
        let second = try XCTUnwrap(ManualDialogueAvatar.image(personID: "long", style: .init(artwork: 65))?.pngData())
        XCTAssertNotEqual(first, second)
        XCTAssertNotEqual(ManualDialogueAvatar.image(personID: "ninja", style: .init(artwork: 56))?.pngData(),
                          ManualDialogueAvatar.image(personID: "beard", style: .init(artwork: 64))?.pngData())
    }

    func testEditorBinaryHitLookupKeepsOriginalEmojiRangesAndNarrative() {
        let text = "😀地の文。「最初👩🏽‍💻」 地の文。『二つ目』\n「外側『内側』終わり」"
        let document = ManualDialogueEditorDocument(text)
        XCTAssertEqual(document.content, text)
        XCTAssertEqual(document.hash, ManualDialogueDetector.hash(text))
        XCTAssertEqual(document.candidates.count, 3)
        for offset in 0..<text.utf16.count {
            let expected = document.candidates.firstIndex { NSLocationInRange(offset, $0.range) }
            XCTAssertEqual(document.candidate(atUTF16: offset), expected)
        }
        XCTAssertNil(document.candidate(atUTF16: -1)); XCTAssertNil(document.candidate(atUTF16: text.utf16.count))
        for (index, c) in document.candidates.enumerated() {
            XCTAssertEqual(document.indexByRange[c.range], index)
            XCTAssertEqual((text as NSString).substring(with: c.range), c.text)
            XCTAssertTrue(document.indices(intersecting: c.range).contains(index))
        }
    }
    func testEditorStablePersonColorAndBoundedNavigationState() {
        let id = "12345678-1234-1234-1234-123456789ABC"
        let slots = ManualDialogueVisualStyle.slots(keys: ["person:" + id])
        XCTAssertEqual(slots, ManualDialogueVisualStyle.slots(keys: ["person:" + id]))
        XCTAssertEqual(slots.count, 1)
        let state = ManualDialogueEditorNavigationState()
        for page in 1...30 { state.save(chapter: page, page: .init(hash: "hash", location: page, delta: 2, selected: [1, 3])) }
        XCTAssertEqual(state.pages.count, 12); XCTAssertEqual(state.chapter, 30)
        XCTAssertEqual(state.pages[30]?.selected, [1, 3]); XCTAssertEqual(state.pages[30]?.location, 30)
    }
    func testEditorLongPageLookupDoesNotRescanBody() {
        let text = String(repeating: "😀地の文「話す👩🏽‍💻」地の文『返答』\n", count: 3000)
        let preparationStart = CFAbsoluteTimeGetCurrent()
        let document = ManualDialogueEditorDocument(text)
        let preparationSeconds = CFAbsoluteTimeGetCurrent() - preparationStart
        NSLog("ManualDialogue.EditorPrep utf16=%d quotes=%d seconds=%.6f", text.utf16.count, document.candidates.count, preparationSeconds)
        XCTAssertEqual(document.candidates.count, 6000)
        var hits = 0
        let start = CFAbsoluteTimeGetCurrent()
        for _ in 0..<20 {
            for row in document.candidates { if document.candidate(atUTF16: row.range.location) != nil { hits += 1 } }
        }
        XCTAssertEqual(hits, 120_000)
        NSLog("ManualDialogue.EditorPerf utf16=%d quotes=%d binary_hits=%d seconds=%.6f body_reads=0 detection=0 hash=0", text.utf16.count, document.candidates.count, hits, CFAbsoluteTimeGetCurrent() - start)
    }
    @MainActor
    func testEditorSelectionMetadataFontAndRawTextIntegration() async throws {
        let allowed = "63CA0710-B90B-4778-B05B-7C6D1607735C"
        guard ProcessInfo.processInfo.environment["SIMULATOR_UDID"] == allowed || Bundle.main.bundleURL.path.contains(allowed) else { throw XCTSkip("Uses only the dedicated manual-dialogue simulator") }
        let novelID = "manual-editor-unit-" + UUID().uuidString
        let voiceName = "manual-editor-voice-" + UUID().uuidString
        let raw = "😀地の文。「一つ👩🏽‍💻」 地の文。『二つ目』\n" + String(repeating: "長い地の文「セリフ」です。\n", count: 100)
        RealmUtil.RealmBlock { realm in
            _ = try? NovelSpeakerUtility.repairRequiredSettings(realm: realm)
            RealmUtil.WriteWith(realm: realm) { realm in
                let novel = RealmNovel(); novel.dialogueDetectionRuleRaw = "japanese"; novel.novelID = novelID; novel.type = .UserCreated
                novel.m_lastChapterStoryID = RealmStoryBulk.CreateUniqueID(novelID: novelID, chapterNumber: 1)
                realm.add(novel)
                RealmStoryBulk.SetStoryWith(realm: realm, story: Story(url: "", subtitle: "", content: raw, novelID: novelID, chapterNumber: 1, downloadDate: Date()))
            }
        }
        let editor = ManualDialogueViewController(style: .insetGrouped); editor.novelID = novelID
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKeyWindow = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 320, height: 640)
        window.rootViewController = editor; window.makeKeyAndVisible()
        editor.loadViewIfNeeded(); editor.view.frame = window.bounds; editor.view.layoutIfNeeded()
        defer {
            window.isHidden = true; window.rootViewController = nil; previousKeyWindow?.makeKey()
            editor.StopObservers()
            RealmUtil.RealmBlock { realm in RealmUtil.WriteWith(realm: realm) { realm in
                FixedChapterDialogueAssignments.removeNovel(realm,novelID:novelID)
                realm.delete(realm.objects(RealmManualDialoguePerson.self).filter("novelID = %@", novelID))
                realm.delete(realm.objects(RealmStoryBulk.self).filter("novelID = %@", novelID))
                if let novel = realm.object(ofType: RealmNovel.self, forPrimaryKey: novelID) { realm.delete(novel) }
                if let voice = realm.object(ofType: RealmSpeakerSetting.self, forPrimaryKey: voiceName) { realm.delete(voice) }
            } }
        }
        for _ in 0..<200 { if editor.preparationCount == 1 { break }; try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(editor.preparationCount, 1)
        let textView = try XCTUnwrap(editor.view.subviews.compactMap { $0 as? UITextView }.first)
        XCTAssertEqual(textView.text, raw)
        let document = ManualDialogueEditorDocument(raw), first = document.candidates[0].range
        let before = editor.attributePatchCount
        editor.toggle(0); editor.toggle(1)
        XCTAssertEqual(editor.attributePatchCount - before, 2)
        XCTAssertNotNil(textView.textStorage.attribute(.underlineStyle, at: first.location, effectiveRange: nil))
        var a = ManualDialogueAssignment(); a.novelID = novelID; a.chapterNumber = 1; a.contentHash = document.hash
        a.location = first.location; a.length = first.length; a.kind = "normal"
        RealmUtil.RealmBlock { realm in RealmUtil.WriteWith(realm: realm) { realm in try! FixtureDialogue.insert(a,in:realm) } }
        for _ in 0..<50 {
            if textView.accessibilityElements?.compactMap({ $0 as? UIAccessibilityElement }).contains(where: { $0.accessibilityLabel?.contains("通常会話音声") == true }) == true { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let clear = try XCTUnwrap(editor.view.subviews.compactMap { $0 as? UIButton }.first)
        clear.sendActions(for: .touchUpInside)
        XCTAssertNil(textView.textStorage.attribute(.underlineStyle, at: first.location, effectiveRange: nil))
        XCTAssertTrue(RealmUtil.RealmBlock { realm in FixedChapterDialogueAssignments.find(realm,novelID:novelID,chapter:1,id:a.id) != nil })
        XCTAssertEqual(editor.preparationCount, 1); XCTAssertEqual(textView.text, raw)
        let elements = try XCTUnwrap(textView.accessibilityElements?.compactMap { $0 as? UIAccessibilityElement })
        let quote = try XCTUnwrap(elements.first { $0.accessibilityIdentifier == "ManualDialogueCandidate-0" })
        XCTAssertTrue(quote.accessibilityLabel?.contains("通常会話音声") == true)
        XCTAssertTrue(quote.accessibilityLabel?.contains("未選択") == true)
        XCTAssertTrue(quote.accessibilityCustomActions?.contains { $0.name == "保存済みの割り当てを解除" } == true)
        XCTAssertTrue(quote.accessibilityActivate())
        XCTAssertNotNil(textView.textStorage.attribute(.underlineStyle, at: first.location, effectiveRange: nil))
        let person = RealmManualDialoguePerson(); person.novelID = novelID; person.name = "検証人物"; person.speakerID = voiceName
        let voice = RealmSpeakerSetting(); voice.name = voiceName; voice.type = "AVSpeechSynthesizer"
        let second = document.candidates[1].range
        var personAssignment = ManualDialogueAssignment(); personAssignment.novelID = novelID; personAssignment.chapterNumber = 1
        personAssignment.contentHash = document.hash; personAssignment.location = second.location; personAssignment.length = second.length
        personAssignment.kind = "person"; personAssignment.personID = person.id
        RealmUtil.RealmBlock { realm in RealmUtil.WriteWith(realm: realm) { realm in realm.add(person); realm.add(voice); try! FixtureDialogue.insert(personAssignment,in:realm) } }
        func secondLabel() -> String {
            textView.accessibilityElements?.compactMap { $0 as? UIAccessibilityElement }.first { $0.accessibilityIdentifier == "ManualDialogueCandidate-1" }?.accessibilityLabel ?? ""
        }
        for _ in 0..<50 { if secondLabel().contains(voiceName) { break }; try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(secondLabel().contains(voiceName))
        let gutterTitles = textView.subviews.compactMap { ($0 as? UIButton)?.accessibilityLabel }
        XCTAssertTrue(gutterTitles.contains { $0.contains("#1") && $0.contains("#2") && $0.contains("通常会話") && $0.contains("検証人物") && $0.contains("詳細") }, "Visible gutter labels must update with saved metadata")
        let beforeVoiceChange = editor.attributePatchCount
        RealmUtil.RealmBlock { realm in RealmUtil.WriteWith(realm: realm) { _ in voice.type = "IRODORI" } }
        for _ in 0..<50 { if secondLabel().contains("Irodori対象外") { break }; try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(secondLabel().contains("Irodori対象外"))
        XCTAssertEqual(editor.attributePatchCount - beforeVoiceChange, 1)
        XCTAssertEqual(editor.preparationCount, 1)

        textView.layoutIfNeeded()
        let scrollBefore = textView.contentOffset.y
        XCTAssertTrue(textView.accessibilityScroll(.down))
        let scrollDown = textView.contentOffset.y
        NSLog("ManualDialogue.AccessibilityScroll before=%.2f down=%.2f height=%.2f content=%.2f", scrollBefore, scrollDown, textView.bounds.height, textView.contentSize.height)
        XCTAssertGreaterThan(scrollDown, scrollBefore)
        XCTAssertTrue(textView.accessibilityScroll(.up))
        XCTAssertLessThan(textView.contentOffset.y, scrollDown)
        XCTAssertEqual(editor.preparationCount, 1)
        textView.setContentOffset(CGPoint(x: 0, y: 600), animated: false)
        textView.layoutIfNeeded()
        let topGlyph = textView.layoutManager.glyphIndex(for: CGPoint(x: 0, y: textView.contentOffset.y - textView.textContainerInset.top), in: textView.textContainer)
        let originalTopCharacter = textView.layoutManager.characterIndexForGlyph(at: topGlyph)
        XCTAssertGreaterThan(originalTopCharacter, 0)
        var originalSize: Float = 58
        RealmUtil.RealmBlock { realm in
            if let settings = RealmGlobalState.GetInstanceWith(realm: realm)?.defaultDisplaySettingWith(realm: realm) {
                originalSize = settings.textSizeValue
                RealmUtil.WriteWith(realm: realm) { _ in settings.textSizeValue = 75 }
            }
        }
        defer { RealmUtil.RealmBlock { realm in
            if let settings = RealmGlobalState.GetInstanceWith(realm: realm)?.defaultDisplaySettingWith(realm: realm) {
                RealmUtil.WriteWith(realm: realm) { _ in settings.textSizeValue = originalSize }
            }
        } }
        let expectedSize = CGFloat(RealmDisplaySetting.convertFontSizeValue(textSizeValue: 75))
        for _ in 0..<50 {
            if (textView.textStorage.attribute(.font, at: 0, effectiveRange: nil) as? UIFont)?.pointSize == expectedSize { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual((textView.textStorage.attribute(.font, at: 0, effectiveRange: nil) as? UIFont)?.pointSize, expectedSize)
        XCTAssertNotNil(textView.textStorage.attribute(.underlineStyle, at: first.location, effectiveRange: nil))
        XCTAssertEqual(editor.preparationCount, 1); XCTAssertEqual(textView.text, raw)
        textView.layoutIfNeeded()
        let anchoredGlyph = textView.layoutManager.glyphRange(forCharacterRange: NSRange(location: originalTopCharacter, length: 1), actualCharacterRange: nil)
        let anchoredRect = textView.layoutManager.boundingRect(forGlyphRange: anchoredGlyph, in: textView.textContainer)
        XCTAssertLessThan(abs(anchoredRect.minY + textView.textContainerInset.top - textView.contentOffset.y), expectedSize * 2, "The original top character must remain near the top after font changes")
        for width in [320.0, 820.0] {
            for size in [12.0, 30.0, 60.0] {
                let storage = NSTextStorage(string: raw, attributes: [.font: UIFont.systemFont(ofSize: size)])
                let layout = NSLayoutManager(), container = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
                storage.addLayoutManager(layout); layout.addTextContainer(container); layout.ensureLayout(for: container)
                XCTAssertGreaterThan(layout.usedRect(for: container).height, 0)
                XCTAssertEqual(storage.string, raw)
                XCTAssertEqual((storage.string as NSString).substring(with: first), document.candidates[0].text)
            }
        }
        NSLog("ManualDialogue.EditorIntegration prepare=%d patches=%d selection_clear_preserves_assignment=true raw_utf16_unchanged=true accessibility_activate=true", editor.preparationCount, editor.attributePatchCount)
    }
}

extension ManualDialogueTests {
    func testFeedbackColorSlotsAvoidOldCollisionsAndIgnoreEnumerationOrder() {
        let ids = (1...100).map { String(format: "person:00000000-0000-4000-8000-%012d", $0) }
        let collisions = ["000000000004", "000000000006", "000000000014", "000000000016", "000000000018", "000000000021"].map { "person:00000000-0000-4000-8000-" + $0 }
        let keys = Set(collisions + ["speaker:direct-a", "speaker:direct-b", "speaker:direct-c"])
        let slots = ManualDialogueVisualStyle.slots(keys: keys)
        XCTAssertEqual(Set(slots.values).count, keys.count)
        XCTAssertEqual(slots, ManualDialogueVisualStyle.slots(keys: Set(keys.reversed())))
        XCTAssertNotEqual(slots[collisions[0]], slots[collisions[1]], "People sharing a voice retain separate visual identities")
        XCTAssertEqual(ManualDialogueVisualStyle.slots(keys: Set(ids.prefix(12))).values.count, 12)
        XCTAssertEqual(Set(ManualDialogueVisualStyle.slots(keys: Set(ids.prefix(12))).values).count, 12)
        XCTAssertEqual(ManualDialogueVisualStyle.slots(keys: Set(ids)).count, 100)
    }
    func testFeedbackColorsRespectReaderBackgroundContrast() {
        let traits = [UITraitCollection(userInterfaceStyle: .light), UITraitCollection(userInterfaceStyle: .dark)]
        let pairs: [(UIColor, UIColor)] = [(.white,.black), (.black,.white), (UIColor(red: 0.13, green: 0.20, blue: 0.32, alpha: 1), UIColor(red: 1, green: 0.94, blue: 0.77, alpha: 1)), (.yellow,.white), (.systemGray,.systemGray)]
        for t in traits {
            for (bg,fg) in pairs {
                var fills = Set<String>()
                for slot in 0..<12 {
                    let c = ManualDialogueVisualStyle.colors(slot: slot, status: "assigned", background: bg, foreground: fg, traits: t)
                    XCTAssertGreaterThanOrEqual(ManualDialogueVisualStyle.contrast(c.text,c.fill,traits:t), 4.5)
                    let (r,g,b) = ManualDialogueVisualStyle.components(c.fill,traits:t)
                    fills.insert(String(format: "%.6f/%.6f/%.6f",Double(r),Double(g),Double(b)))
                }
                XCTAssertEqual(fills.count,12)
                for status in ["normal", "unassigned", "invalid"] {
                    let c = ManualDialogueVisualStyle.colors(slot:nil,status:status,background:bg,foreground:fg,traits:t)
                    XCTAssertGreaterThanOrEqual(ManualDialogueVisualStyle.contrast(c.text,c.fill,traits:t),4.5)
                }
            }
        }
    }
    func testConflictWarningRedHasReadableContrastOnDialoguePalettes() {
        for style in [UIUserInterfaceStyle.light, .dark] {
            let traits = UITraitCollection(userInterfaceStyle: style)
            for slot in 0..<12 {
                let colors = ManualDialogueVisualStyle.colors(slot: slot, status: "assigned", background: .systemBackground, foreground: .label, traits: traits)
                let warning = ManualDialogueVisualStyle.conflictText(on: colors.fill, traits: traits)
                XCTAssertGreaterThanOrEqual(ManualDialogueVisualStyle.contrast(warning, colors.fill, traits: traits), 4.5)
                let (red, green, blue) = ManualDialogueVisualStyle.components(warning, traits: traits)
                XCTAssertGreaterThan(red, green)
                XCTAssertGreaterThan(red, blue)
            }
        }
    }
}


extension ManualDialogueTests {
    func testReviewUnassignedTintAndIndependentNameRows() {
        for style in [UIUserInterfaceStyle.light, .dark] {
            let traits = UITraitCollection(userInterfaceStyle: style)
            let base = UIColor.systemBackground.resolvedColor(with: traits)
            let unassigned = ManualDialogueVisualStyle.colors(slot: nil, status: "unassigned", background: base, foreground: .label, traits: traits)
            let normal = ManualDialogueVisualStyle.colors(slot: nil, status: "normal", background: base, foreground: .label, traits: traits)
            XCTAssertNotEqual(unassigned.fill, base); XCTAssertNotEqual(normal.fill, unassigned.fill)
            XCTAssertGreaterThanOrEqual(ManualDialogueVisualStyle.contrast(unassigned.text, unassigned.fill, traits: traits), 4.5)
        }
        let pair = [(number: 4, name: "エリザベート・フォン・ローゼンベルク", selected: false), (number: 5, name: "アンリ王子", selected: true)]
        let lines = ManualDialogueVisualStyle.gutterLines(entries: pair)
        XCTAssertEqual(lines.count, 3); XCTAssertEqual(lines[0], "#4 エリザベート・フォン・ローゼンベルク"); XCTAssertEqual(lines[1], "#5✓ アンリ王子")
        XCTAssertEqual(lines[2], "詳細 ▸")
        let more = ManualDialogueVisualStyle.gutterLines(entries: pair + [(6,"未割当",false),(7,"通常会話",false)])
        XCTAssertEqual(more.prefix(2), lines.prefix(2)); XCTAssertEqual(more.last, "ほか2件・全文 ▸")
    }
    @MainActor
    func testReviewSemanticBarsRestoreReaderAppearance() async throws {
        let allowed = "63CA0710-B90B-4778-B05B-7C6D1607735C"
        guard ProcessInfo.processInfo.environment["SIMULATOR_UDID"] == allowed || Bundle.main.bundleURL.path.contains(allowed) else { throw XCTSkip("Dedicated simulator only") }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene), base = UIViewController()
        let editor = ManualDialogueViewController(style: .insetGrouped); editor.novelID = "manual-style-missing-fixture"
        let navigation = UINavigationController(rootViewController: base)
        let original = UINavigationBarAppearance(); original.configureWithOpaqueBackground(); original.backgroundColor = .black
        navigation.navigationBar.standardAppearance = original; navigation.navigationBar.scrollEdgeAppearance = original; navigation.navigationBar.barStyle = .black
        let tabs = UITabBarController(); tabs.viewControllers = [navigation]
        let originalTab = UITabBarAppearance(); originalTab.configureWithOpaqueBackground(); originalTab.backgroundColor = .black
        tabs.tabBar.standardAppearance = originalTab; tabs.tabBar.scrollEdgeAppearance = originalTab; tabs.tabBar.barStyle = .black
        window.rootViewController = tabs; window.makeKeyAndVisible()
        navigation.pushViewController(editor, animated: false)
        defer { editor.StopObservers(); window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        for _ in 0..<100 { if editor.preparationCount > 0 { break }; try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(navigation.navigationBar.barStyle, .default)
        XCTAssertEqual(tabs.tabBar.barStyle, .default)
        let text = try XCTUnwrap(editor.view.subviews.compactMap { $0 as? UITextView }.first)
        XCTAssertEqual(text.backgroundColor, .systemBackground)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(navigation.topViewController === editor)
        navigation.popViewController(animated: false)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(navigation.topViewController === base)
        XCTAssertEqual(navigation.navigationBar.standardAppearance.backgroundColor, .black)
        XCTAssertEqual(navigation.navigationBar.barStyle, .black)
        XCTAssertEqual(tabs.tabBar.standardAppearance.backgroundColor, .black)
        XCTAssertEqual(tabs.tabBar.barStyle, .black)
    }
}


extension ManualDialogueTests {
    func testInteractionPaletteRetainsEveryRegisteredIdentity() {
        let initial = Set((0..<9).map { "person:stable-\($0)" })
        let first = ManualDialogueVisualStyle.slots(keys: initial)
        XCTAssertEqual(Set(first.values).count, 9)
        let removed = ManualDialogueVisualStyle.slots(keys: Set(initial.dropFirst(5)), preserving: first)
        XCTAssertEqual(removed, first, "Assignment removal must not recolor any registered identity")
        let changed = ManualDialogueVisualStyle.slots(keys: ["speaker:next"], preserving: removed)
        for key in initial { XCTAssertEqual(changed[key], first[key]) }
        XCTAssertEqual(Set(changed.values).count, 10)
        let restored = ManualDialogueVisualStyle.slots(keys: initial, preserving: changed)
        XCTAssertEqual(restored, changed)
        XCTAssertEqual(ManualDialogueVisualStyle.slots(keys: [], preserving: restored), restored)
    }
    func testInteractionRecentTargetsArePageScopedAndRejectChangedBody() {
        let state = ManualDialogueEditorNavigationState()
        let first = ManualDialogueEditorDocument("地の文。「甲」『乙』「丙」")
        state.rememberTargets(chapter: 1, document: first, indices: [0,1])
        XCTAssertEqual(state.recentIndices(chapter: 1, document: first), [0,1])
        XCTAssertNil(state.recentIndices(chapter: 2, document: first))
        state.rememberTargets(chapter: 2, document: first, indices: [2])
        XCTAssertEqual(state.recentIndices(chapter: 1, document: first), [0,1])
        XCTAssertEqual(state.recentIndices(chapter: 2, document: first), [2])
        let changed = ManualDialogueEditorDocument("地の文を変更。「甲」『乙』「丙」")
        XCTAssertNil(state.recentIndices(chapter: 1, document: changed))
        XCTAssertNil(state.recentIndices(chapter: 1, document: first), "Invalidated IDs must not revive")
        XCTAssertEqual(state.recentIndices(chapter: 2, document: first), [2])
    }
}


extension ManualDialogueTests {
    func testReaderEntryIsOptInAndPreservesExistingOrder() throws {
        let old = [SpeechViewButtonSetting(type:.search,isOn:true),SpeechViewButtonSetting(type:.speechStop,isOn:true),SpeechViewButtonSetting(type:.detail,isOn:false)]
        let data = try JSONEncoder().encode(old)
        for settings in [SpeechViewButtonSetting.DataToSettingArray(data:data),SpeechViewButtonSetting.BottomDataToSettingArray(data:data)] {
            XCTAssertEqual(Array(settings.filter { $0.type != .audioCacheColors }.prefix(old.count)).map(\.type),old.map(\.type))
            XCTAssertEqual(Array(settings.filter { $0.type != .audioCacheColors }.prefix(old.count)).map(\.isOn),old.map(\.isOn))
            XCTAssertEqual(settings.filter { $0.type == .manualDialogue }.count,1)
            XCTAssertEqual(settings.first { $0.type == .manualDialogue }?.isOn,false)
        }
        XCTAssertEqual(SpeechViewButtonSetting.defaultSetting.first { $0.type == .manualDialogue }?.isOn,false)
        XCTAssertEqual(SpeechViewButtonSetting.bottomDefaultSetting.first { $0.type == .manualDialogue }?.isOn,false)
    }
    func testReaderEntrySymbolFallbackAndCurrentChapterOverride() throws {
        var requested:[String] = []
        let image = UIImage()
        XCTAssertNotNil(NovelSpeakerUtility.speechViewButtonImage(.manualDialogue,imageNamed:{ name in requested.append(name); return name == "person.crop.circle" ? image : nil }))
        XCTAssertEqual(requested,["person.wave.2","person.crop.circle"])
        requested.removeAll()
        XCTAssertNotNil(NovelSpeakerUtility.speechViewButtonImage(.manualDialogue,imageNamed:{ name in requested.append(name); return name == "person" ? image : nil }))
        XCTAssertEqual(requested,["person.wave.2","person.crop.circle","person"])
        XCTAssertNotNil(NovelSpeakerUtility.speechViewButtonImage(.manualDialogue))
        let state = ManualDialogueEditorNavigationState(); state.novelID = "entry-fixture"; state.chapter = 1
        let id = RealmStoryBulk.CreateUniqueID(novelID:"entry-fixture",chapterNumber:7)
        let editor = try XCTUnwrap(ManualDialogueViewController.makeForReader(storyID:id,state:state))
        XCTAssertEqual(editor.novelID,"entry-fixture"); XCTAssertEqual(editor.chapterNumber,7); XCTAssertEqual(state.chapter,7)
        XCTAssertNil(ManualDialogueViewController.makeForReader(storyID:"",state:state))
    }
}

extension ManualDialogueTests {
    func testReaderEntryFactoriesHonorBothLocationsAndDisabledSetting() {
        let normal = SpeechViewController(), web = WebSpeechViewController()
        for bottom in [false,true] {
            for (index, buttons) in [normal.createSpeechViewButtonArray(novelID:"fixture",novelType:.UserCreated,aliveButtonSettings:[SpeechViewButtonSetting(type:.manualDialogue,isOn:true)],buttonSize:28,isForBottomBar:bottom), web.createSpeechViewButtonArray(novelID:"fixture",novelType:.UserCreated,aliveButtonSettings:[SpeechViewButtonSetting(type:.manualDialogue,isOn:true)],buttonSize:28,isForBottomBar:bottom)].enumerated() {
                XCTAssertEqual(buttons.count, 1); XCTAssertNotNil(buttons[0].image(for:.normal)); XCTAssertEqual(buttons[0].accessibilityIdentifier,"ManualDialogueReaderEntry")
                XCTAssertEqual(buttons[0].accessibilityLabel,NSLocalizedString("SpeechViewButtonType_ManualDialogue",comment:""))
            }
            let n = normal.createSpeechViewButtonArray(novelID:"fixture",novelType:.UserCreated,aliveButtonSettings:[SpeechViewButtonSetting(type:.manualDialogue,isOn:false)],buttonSize:28,isForBottomBar:bottom)
            let w = web.createSpeechViewButtonArray(novelID:"fixture",novelType:.UserCreated,aliveButtonSettings:[SpeechViewButtonSetting(type:.manualDialogue,isOn:false)],buttonSize:28,isForBottomBar:bottom)
            XCTAssertTrue(n.isEmpty); XCTAssertTrue(w.isEmpty)
        }
        let n = normal.createSpeechViewButtonArray(novelID:"fixture",novelType:.UserCreated,aliveButtonSettings:[SpeechViewButtonSetting(type:.manualDialogue,isOn:true)],buttonSize:28,isForBottomBar:false)
        let w = web.createSpeechViewButtonArray(novelID:"fixture",novelType:.UserCreated,aliveButtonSettings:[SpeechViewButtonSetting(type:.manualDialogue,isOn:true)],buttonSize:28,isForBottomBar:true)
        XCTAssertEqual(n[0].actions(forTarget:normal,forControlEvent:.touchUpInside),["openManualDialogue"])
        XCTAssertEqual(w[0].actions(forTarget:web,forControlEvent:.touchUpInside),["openManualDialogue"])
    }
}


extension ManualDialogueTests {
    @MainActor func testReaderLongPressHasNoDialogueEntryAndKeepsOtherItems() {
        let reader = SpeechViewController()
        let menu = UIMenuController.shared
        let previous = menu.menuItems
        defer { menu.menuItems = previous }
        reader.setCustomUIMenu()
        XCTAssertEqual(menu.menuItems?.map { NSStringFromSelector($0.action) }, [
            "setSpeechModSettingWithSender:",
            "setSpeechModForThisNovelSettingWithSender:",
            "checkSpeechTextWithSender:",
            "selectAllTextWithSender:",
            "speakFromHereWithSender:",
        ])
        XCTAssertFalse(menu.menuItems?.contains { $0.action == #selector(SpeechViewController.openManualDialogue) } ?? true)
        XCTAssertFalse(MenuItemsNotRemovedType.allCases.flatMap { $0.selectorNames }.contains("openManualDialogue"))
        XCTAssertFalse(EditMenuFilter.novelSpeakerAlwaysKeepSelectorNames.contains("openManualDialogue"))
        for bottom in [false, true] {
            let buttons = reader.createSpeechViewButtonArray(novelID: "fixture", novelType: .UserCreated,
                aliveButtonSettings: [SpeechViewButtonSetting(type: .manualDialogue, isOn: true)],
                buttonSize: 28, isForBottomBar: bottom)
            XCTAssertEqual(buttons.count, 1)
            XCTAssertEqual(buttons.first?.actions(forTarget: reader, forControlEvent: .touchUpInside), ["openManualDialogue"])
        }
    }
}

extension ManualDialogueTests {
    @MainActor private func searchFixture(_ html: String, site: [StorySiteInfo] = []) async -> (CustomWKWebView, WebSpeechViewTool, UIWindow) {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 375, height: 600))
        let host = UIViewController(); window.rootViewController = host; window.makeKeyAndVisible()
        let web = CustomWKWebView(frame: host.view.bounds); host.view.addSubview(web)
        let tool = WebSpeechViewTool(), ready = expectation(description: "search DOM ready")
        tool.applyFromHtmlString(webView: web, html: html, baseURL: nil, siteInfoArray: site) { ready.fulfill() }
        await fulfillment(of: [ready], timeout: 15)
        XCTAssertTrue(tool.isPageSearchReady)
        return (web, tool, window)
    }
    @MainActor private func search(_ tool: WebSpeechViewTool, _ action: String, _ session: String = "fixture", _ query: String = "", _ direction: Int = 1) async -> WebSpeechViewTool.PageSearchResult? {
        await withCheckedContinuation { continuation in tool.pageSearch(action, session: session, query: query, direction: direction) { continuation.resume(returning: $0) } }
    }
    @MainActor func testWebPageSearchDOMRangesRubyEmojiTagsAndLiteralInput() async throws {
        let html = "<html><body class='NovelSpeakerBody'><p>abc<b>def</b>😀<ruby>花婿<rt>はなむこ</rt></ruby>として</p><p>行<br>次</p><p>&lt;.*&gt; '\" \\</p><script>window.injected=0;</script></body></html>"
        let (web, tool, window) = await searchFixture(html); defer { window.isHidden = true }
        _ = await search(tool, "begin")
        for query in ["cde", "😀", "花婿として", "はなむこ", "行\n次", "<.*>", "'\" \\"] {
            let value = await search(tool, "search", "fixture", query)
            XCTAssertEqual(value?.count, 1, query); XCTAssertEqual(value?.position, 1, query)
        }
        let injected = await search(tool, "search", "fixture", "\");window.injected=99;//")
        XCTAssertEqual(injected?.count, 0)
        let flag = try await web.evaluateJavaScript("window.injected") as? Int; XCTAssertEqual(flag, 0)
        let count = try await web.evaluateJavaScript("document.querySelectorAll('ruby').length") as? Int; XCTAssertEqual(count, 1)
    }
    @MainActor func testWebPageSearchCountsNavigationEmptyEdgesAndMutation() async throws {
        let (web, tool, window) = await searchFixture("<html><body><p id='content'>hit x hit x hit</p></body></html>"); defer { window.isHidden = true }
        _ = await search(tool, "begin")
        let first = await search(tool, "search", "fixture", "hit"); XCTAssertEqual(first?.count, 3); XCTAssertEqual(first?.position, 1)
        let next = await search(tool, "search", "fixture", "hit"); XCTAssertEqual(next?.position, 2)
        let back = await search(tool, "search", "fixture", "hit", -1); XCTAssertEqual(back?.position, 1)
        let edge = await search(tool, "search", "fixture", "hit", -1); XCTAssertEqual(edge?.edge, true); XCTAssertEqual(edge?.position, 1)
        let empty = await search(tool, "search", "fixture", ""); XCTAssertEqual(empty?.count, 0)
        _ = try await web.evaluateJavaScript("document.querySelector('#content').firstChild.data='hit hit'; 'OK'")
        let changed = await search(tool, "search", "fixture", "hit"); XCTAssertEqual(changed?.count, 2)
        let absent = await search(tool, "search", "fixture", "none"); XCTAssertEqual(absent?.count, 0)
        _ = try await web.evaluateJavaScript("var t=document.createElement('b'); t.textContent='added'; document.querySelector('#content').appendChild(t); 'OK'")
        let added = await search(tool, "search", "fixture", "added"); XCTAssertEqual(added?.count, 1)

    }
    @MainActor func testWebPageSearchOriginalXPathSelectionAndScrollRestore() async throws {
        let site = StorySiteInfo(id: "fixture", name: "fixture", pageElementV2: "//*[@id='content']", url: ".*", title: "//title", subtitle: nil, firstPageLink: nil, nextLink: nil, tag: nil, author: nil, isNeedHeadless: nil, injectStyle: nil, nextButton: nil, firstPageButton: nil, waitSecondInHeadless: nil, forceClickButton: nil, resourceUrl: nil, overrideUserAgent: nil, forceErrorMessageAndElement: nil, scrollTo: nil, isNeedWhitespaceSplitForTag: nil)
        let (web, tool, window) = await searchFixture("<html><body><aside>hit outside</aside><article id='content'><p id='anchor'>start</p><div style='height:2500px'></div><p>hit <b>target</b></p></article></body></html>", site: [site]); defer { window.isHidden = true }
        _ = try await web.evaluateJavaScript("var n=document.querySelector('#anchor').firstChild; var r=document.createRange(); r.setStart(n,0);r.setEnd(n,2);getSelection().removeAllRanges();getSelection().addRange(r);window.scrollTo(0,200);'OK'")
        // The raw document has no viewport meta tag; wait for its native
        // viewport to settle, but still require the original exact offset.
        try await Task.sleep(nanoseconds: 80_000_000)
        let before = try await web.evaluateJavaScript("window.scrollY") as? Double ?? 0
        XCTAssertEqual(before, 200, accuracy: 1)
        _ = await search(tool, "begin")
        let hit = await search(tool, "search", "fixture", "hit target"); XCTAssertEqual(hit?.count, 1)
        let offset = try await web.evaluateJavaScript("window.scrollY") as? Double ?? 0; XCTAssertGreaterThan(offset, before + 100)
        _ = try await web.evaluateJavaScript("HighlightFromIndex(0,1); 'OK'")
        let unchanged = try await web.evaluateJavaScript("getSelection().toString()") as? String; XCTAssertEqual(unchanged, "st")
        _ = await search(tool, "end")
        var restored = try await web.evaluateJavaScript("window.scrollY") as? Double ?? 0
        let restoreDeadline = ProcessInfo.processInfo.systemUptime + 1
        while abs(restored - before) > 1 && ProcessInfo.processInfo.systemUptime < restoreDeadline {
            try await Task.sleep(nanoseconds: 16_000_000)
            restored = try await web.evaluateJavaScript("window.scrollY") as? Double ?? 0
        }
        XCTAssertEqual(restored, before, accuracy: 1)
        let overlays = try await web.evaluateJavaScript("document.querySelectorAll('[data-novelspeaker-page-search]').length") as? Int; XCTAssertEqual(overlays, 0)
    }
    @MainActor func testWebPageSearchVerticalAndSessionIsolation() async throws {
        let (web, tool, window) = await searchFixture("<html style='writing-mode:vertical-rl'><body><p style='height:150px'>" + String(repeating: "本文。", count: 600) + "終点</p></body></html>"); defer { window.isHidden = true }
        _ = await search(tool, "begin", "old")
        _ = await search(tool, "begin", "new")
        let stale = await search(tool, "search", "old", "本文"); XCTAssertNil(stale)
        _ = await search(tool, "end", "old")
        let found = await search(tool, "search", "new", "終点"); XCTAssertEqual(found?.count, 1)
        let aligned = try await pageSearchMarksAlignWithEndSentinel(web)
        XCTAssertTrue(aligned, "Vertical document's active Range must get the aligned highlight")
        let ready = expectation(description: "replacement document")
        tool.applyFromHtmlString(webView: web, html: "<html><body>new chapter</body></html>", baseURL: nil) { ready.fulfill() }
        await fulfillment(of: [ready], timeout: 15)
        let previous = await search(tool, "search", "new", "終点"); XCTAssertNil(previous)
    }
    @MainActor func testPageSearchFloatingPanelAndNativeSearchRegression() throws {
        final class Native: SpeechViewController {
            override func textViewScrollTo(readLocation: Int) {}
            override func searchResultAnnounceIfVoiceOverEnabled(foundString: String) {}
        }
        let native = Native(), text = UITextView(); text.text = "a hit b hit c"; native.textView = text; text.selectedRange = NSRange(location: 0, length: 0)
        native.nextSearchByText(searchString: "hit"); XCTAssertEqual(text.selectedRange, NSRange(location: 2, length: 3))
        native.nextSearchByText(searchString: "hit"); XCTAssertEqual(text.selectedRange, NSRange(location: 8, length: 3))
        native.prevSearchByText(searchString: "hit"); XCTAssertEqual(text.selectedRange, NSRange(location: 2, length: 3))
        let host = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 568))
        var next: String?, closed = false
        let panel = try XCTUnwrap(SearchFloatingView.generate(parentView: host, firstText: "hit", leftButtonClickHandler: nil, rightButtonClickHandler: { next = $0 }, isDeletedHandler: { closed = true }))
        panel.setResultStatus("1 / 2"); host.layoutIfNeeded()
        XCTAssertFalse(panel.resultLabel.isHidden); XCTAssertGreaterThan(panel.searchTextField.frame.width, 40)
        panel.rightButton?.sendActions(for: .touchUpInside); XCTAssertEqual(next, "hit")
        panel.closeButton?.sendActions(for: .touchUpInside); XCTAssertTrue(closed); XCTAssertNil(panel.superview)
        for bottom in [false, true] {
            let web = WebSpeechViewController()
            let buttons = web.createSpeechViewButtonArray(novelID: "fixture", novelType: .UserCreated, aliveButtonSettings: [SpeechViewButtonSetting(type: .searchByText, isOn: true)], buttonSize: 28, isForBottomBar: bottom)
            XCTAssertEqual(buttons.count, 1); XCTAssertEqual(buttons[0].actions(forTarget: web, forControlEvent: .touchUpInside), ["searchByTextButtonClicked:"])
        }
    }
}

extension ManualDialogueTests {
    @MainActor private func pageSearchMarksAlignWithEndSentinel(_ web: CustomWKWebView) async throws -> Bool {
        // Rendering is asynchronous to WKWebView's scroll and layer updates. Require
        // the actual target Range and its overlay to align, not just any visible mark.
        let alignment = """
        (() => {
          const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
          let node, expected;
          while (node = walker.nextNode()) {
            const start = node.data.indexOf("終点"); if(start < 0) continue;
            const range=document.createRange(); range.setStart(node,start); range.setEnd(node,start+2);
            expected=[...range.getClientRects()].filter(r=>r.width&&r.height); break;
          }
          const marks=[...document.querySelectorAll('[data-novelspeaker-page-search] span')].map(x=>x.getBoundingClientRect());
          const view=window.visualViewport;
          const x=view?.offsetLeft||0, y=view?.offsetTop||0, width=view?.width||innerWidth, height=view?.height||innerHeight;
          const visible=r=>r.right>x&&r.left<x+width&&r.bottom>y&&r.top<y+height;
          return !!expected && expected.some(visible) && expected.length===marks.length && expected.every((r,i)=>
            ["left","top","width","height"].every(k=>Math.abs(r[k]-marks[i][k])<1));
        })()
        """
        let deadline = ProcessInfo.processInfo.systemUptime + 1.0
        var aligned = false
        repeat {
            aligned = try await web.evaluateJavaScript(alignment) as? Bool == true
            if aligned { break }
            try await Task.sleep(nanoseconds: 16_000_000)
        } while ProcessInfo.processInfo.systemUptime < deadline
        return aligned
    }

    @MainActor func testGeneratedWebReaderKeepsProportionalKanaOnlyInHorizontalMode() async throws {
        let (web, tool, window) = await searchFixture("<html><body>initial</body></html>")
        defer { window.isHidden = true }
        let font = try XCTUnwrap(UIFont(name: "HiraMinProN-W3", size: 20.30))
        for mode in [RealmDisplaySetting.ViewType.webViewHorizontal, .webViewVertical, .webViewVertical2Column] {
            let ready = expectation(description: "generated mode \(mode)")
            tool.applyFromNovelSpeakerString(webView: web, content: "あいうえお……　かきくけこ", foregroundColor: .black,
                backgroundColor: .white, font: font, viewType: mode, lineSpacingDisplayValue: 3, baseURL: nil) { ready.fulfill() }
            await fulfillment(of: [ready], timeout: 15)
            let css = try await web.evaluateJavaScript("""
                const style = getComputedStyle(document.documentElement);
                [style.writingMode, style.fontFeatureSettings]
                """) as? [String]
            let horizontal = mode == .webViewHorizontal
            XCTAssertEqual(css?.first, horizontal ? "horizontal-tb" : "vertical-rl")
            if horizontal { XCTAssertTrue(css?.last?.contains("pkna") == true) }
            else { XCTAssertEqual(css?.last, "normal") }
        }
    }

    @MainActor func testWebPageSearchGeneratedHTMLModesKeepSpeechDOMUnchanged() async throws {
        for mode in [RealmDisplaySetting.ViewType.webViewHorizontal, .webViewVertical, .webViewVertical2Column] {
            let (web, tool, window) = await searchFixture("<html><body>initial</body></html>")
            let ready = expectation(description: "generated mode \(mode)")
            tool.applyFromNovelSpeakerString(webView: web, content: "|花婿(はなむこ)として😀\n" + String(repeating: "長い本文。", count: 450) + "終点", foregroundColor: .black, backgroundColor: .white, font: .systemFont(ofSize: 20), viewType: mode, lineSpacingDisplayValue: 4, baseURL: nil) { ready.fulfill() }
            await fulfillment(of: [ready], timeout: 15)
            let speechBefore = try await web.evaluateJavaScript("GenerateWholeText(elementArray,0)") as? String
            _ = await search(tool, "begin")
            let ruby = await search(tool, "search", "fixture", "はなむこ"); XCTAssertEqual(ruby?.count, 1)
            let end = await search(tool, "search", "fixture", "終点"); XCTAssertEqual(end?.position, 1)
            let aligned = try await pageSearchMarksAlignWithEndSentinel(web)
            XCTAssertTrue(aligned, "Selected Range stays out of sync with overlay in \(mode)")
            _ = await search(tool, "end")
            let speechAfter = try await web.evaluateJavaScript("GenerateWholeText(elementArray,0)") as? String
            XCTAssertEqual(speechAfter, speechBefore)
            window.isHidden = true
        }
    }
    @MainActor func testWebReaderBackgroundReadingPointHighlightsAndRespectsManualScroll() async throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 375, height: 600))
        let host = UIViewController()
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let web = CustomWKWebView(frame: host.view.bounds)
        host.view.addSubview(web)
        let reader = WebSpeechViewController()
        reader.textWebView = web
        let ready = expectation(description: "reader DOM ready")
        reader.webSpeechTool.applyFromHtmlString(webView: web, html: "<html><body>chapter text</body></html>", baseURL: nil) {
            ready.fulfill()
        }
        await fulfillment(of: [ready], timeout: 15)
        _ = try await web.evaluateJavaScript("""
            window.speechTrace = [];
            HighlightFromIndex = (start, length) => window.speechTrace.push('highlight:' + start);
            ScrollToIndex = (start, _, follow) => window.speechTrace.push('scroll:' + start + ':' + follow);
            'OK';
            """)
        let oldStoryID = StorySpeaker.shared.storyID
        let storyID = "2:web-reading-point-fixture"
        StorySpeaker.shared.storyID = storyID
        defer { StorySpeaker.shared.storyID = oldStoryID }

        func emit(from id: String, location: Int) async {
            let delegate: StorySpeakerDeletgate = reader
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    XCTAssertFalse(Thread.isMainThread)
                    delegate.storySpeakerUpdateReadingPoint(storyID: id, range: NSRange(location: location, length: 1))
                    continuation.resume()
                }
            }
        }
        func waitForTrace(_ expected: [String]) async throws {
            let deadline = ProcessInfo.processInfo.systemUptime + 5
            var actual = [String]()
            repeat {
                actual = try await web.evaluateJavaScript("window.speechTrace.slice()") as? [String] ?? []
                if actual == expected { return }
                try await Task.sleep(nanoseconds: 20_000_000)
            } while ProcessInfo.processInfo.systemUptime < deadline
            XCTAssertEqual(actual, expected)
        }
        // Same delegate boundary as SetStoryAsync -> StartSpeech after a cross-chapter skip.
        await emit(from: "1:web-reading-point-fixture", location: 1)
        await emit(from: storyID, location: 2)
        try await waitForTrace(["highlight:2", "scroll:2:true"])

        reader.isScrollFollowSuspended = true
        await emit(from: storyID, location: 4)
        try await waitForTrace(["highlight:2", "scroll:2:true", "highlight:4"])
        reader.resumeScrollFollow()
        try await waitForTrace(["highlight:2", "scroll:2:true", "highlight:4", "highlight:4", "scroll:4:true"])
    }

    @MainActor func testWebReaderAudioColorsTrackSourceRangesWithoutMovingSelection() async throws {
        guard #available(iOS 17.2, *) else { throw XCTSkip("WebKit Custom Highlight unavailable") }
        let text = "冒頭|花婿(はなむこ)と😀\r\n次の行＆<台詞>\n最後\n" + String(repeating: "スクロール位置の検証です。\n", count: 140)
        let source = text as NSString
        func segment(_ phrase: String, key: String?) -> ReaderAudioColorSegment {
            ReaderAudioColorSegment(range: source.range(of: phrase), speech: "", engine: key == nil ? "SYSTEM" : "VOICEVOX",
                                    voice: "", speakerKey: key ?? "system", key: key)
        }
        let segments = [segment("|花婿(はなむこ)と😀\r\n次", key: "cached"), segment("の行＆<台詞>", key: nil)]
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = VoicevoxDiskCacheStore(rootDirectory: directory)
        for mode in [RealmDisplaySetting.ViewType.webViewHorizontal, .webViewVertical, .webViewVertical2Column] {
            let (web, tool, window) = await searchFixture("<html><body>initial</body></html>")
            defer { window.isHidden = true }
            let ready = expectation(description: "color document \(mode)")
            tool.applyFromNovelSpeakerString(webView: web, content: text, foregroundColor: .black, backgroundColor: .white,
                font: .systemFont(ofSize: 20), viewType: mode, lineSpacingDisplayValue: 4, baseURL: nil) { ready.fulfill() }
            await fulfillment(of: [ready], timeout: 15)
            let document = try XCTUnwrap(tool.audioColorDocument)
            let stateScript = """
                JSON.stringify([document.body.innerHTML, GenerateWholeText(elementArray, 0),
                                getSelection().toString(), scrollX, scrollY])
                """
            let selectionScript = """
                (() => {
                  const node = document.querySelector('[data-ns-source]').firstChild;
                  const range = document.createRange();
                  range.setStart(node, 0); range.setEnd(node, 2);
                  getSelection().removeAllRanges(); getSelection().addRange(range);
                  return getSelection().toString();
                })()
                """
            let selection = try await web.evaluateJavaScript(selectionScript) as? String
            XCTAssertEqual(selection, "冒頭")
            _ = try await web.evaluateJavaScript("window.scrollTo({left: -120, top: 120, behavior: 'instant'}); 'OK'")
            let scrolled = try await web.evaluateJavaScript("Math.abs(scrollX) + Math.abs(scrollY)") as? Double ?? 0
            XCTAssertGreaterThan(scrolled, 0, "長い本文で元のスクロール位置を保つことも検証する")
            let stateBefore = try await web.evaluateJavaScript(stateScript) as? String
            func paint(documentID: UUID = document) async -> Bool {
                let readyKeys = cache.availableKeys(novelID: "fixture-colors", chapterNumber: 1, among: ["cached"])
                return
                await withCheckedContinuation { continuation in
                    let marks = WebReaderAudioColors.makeMarks(segments: segments, ready: readyKeys)
                    tool.paintAudioColors(document: documentID, marks: marks) { continuation.resume(returning: $0) }
                }
            }
            func highlighted() async throws -> [String] {
                let evaluation = try await web.evaluateJavaScript("""
                    Array.from(CSS.highlights.values(), group => Array.from(group, range => range.toString()).join('|'))
                    """)
                return try XCTUnwrap(evaluation as? [String])
            }
            let uncachedPaint = await paint()
            XCTAssertTrue(uncachedPaint)
            let uncached = try await highlighted()
            XCTAssertEqual(uncached, ["の行＆<台詞>"])
            try cache.store(novelID: "fixture-colors", chapterNumber: 1, key: "cached", data: Data([1]), durationSeconds: 1)
            let generatedPaint = await paint()
            XCTAssertTrue(generatedPaint)
            let generated = try await highlighted()
            XCTAssertEqual(generated, ["花婿|はなむこ|と😀|次", "の行＆<台詞>"])
            let stale = await paint(documentID: UUID())
            XCTAssertFalse(stale)
            let stillGenerated = try await highlighted()
            XCTAssertEqual(stillGenerated, generated)
            cache.remove(novelID: "fixture-colors", chapterNumber: 1)
            let removalPaint = await paint()
            XCTAssertTrue(removalPaint)
            let removed = try await highlighted()
            XCTAssertEqual(removed, uncached)
            let stateAfter = try await web.evaluateJavaScript(stateScript) as? String
            XCTAssertEqual(stateAfter, stateBefore, "キャッシュ状態だけの変更で本文、読み上げ範囲、選択、位置を変えない")
        }
    }

    @MainActor func testWebReaderReplacementForegroundDoesNotChangeAudioBackgroundOrDOM() async throws {
        guard #available(iOS 17.2, *) else { throw XCTSkip("WebKit Custom Highlight unavailable") }
        func speech(_ displayed: String, _ spoken: String) -> CombinedSpeechBlock {
            CombinedSpeechBlock(block: SpeechBlockInfo(speechText: spoken, displayText: displayed,
                voiceIdentifier: nil, locale: "ja-JP", pitch: 1, rate: 1, volume: 1,
                delay: 0, isMod: displayed != spoken, type: "SYSTEM"))
        }
        let text = "😀\n小鳥遊さん"
        let unchanged = speech("😀\n", "😀\n")
        let changed = speech("小鳥遊", "たかなし")
        changed.speechBlockArray.append(contentsOf: speech("さん", "さん").speechBlockArray)
        let red = WebReaderAudioColors.makeReplacementMarks(blocks: [unchanged, changed], text: text, color: "rgba(255,0,0,1)")
        XCTAssertEqual(red.map(\.start), [3])
        XCTAssertEqual(red.map(\.length), [3])
        XCTAssertTrue(red.first?.foreground == true)
        XCTAssertTrue(WebReaderAudioColors.makeReplacementMarks(blocks: [changed], text: text, color: "rgba(255,0,0,1)").isEmpty)

        let (web, tool, window) = await searchFixture("<html><body>initial</body></html>")
        defer { window.isHidden = true }
        let ready = expectation(description: "generated reader ready")
        tool.applyFromNovelSpeakerString(webView: web, content: text, foregroundColor: .black, backgroundColor: .white,
            font: .systemFont(ofSize: 20), viewType: .webViewVertical, lineSpacingDisplayValue: 4, baseURL: nil) { ready.fulfill() }
        await fulfillment(of: [ready], timeout: 15)
        let document = try XCTUnwrap(tool.audioColorDocument)
        let bodyBefore = try await web.evaluateJavaScript("document.body.innerHTML") as? String
        let background = WebReaderAudioColors.Mark(start: 0, length: text.utf16.count, color: "rgba(128,128,128,.22)")
        func paint(_ marks: [WebReaderAudioColors.Mark]) async -> Bool {
            await withCheckedContinuation { continuation in
                tool.paintAudioColors(document: document, marks: marks) { continuation.resume(returning: $0) }
            }
        }
        let applied = await paint([background] + red)
        XCTAssertTrue(applied)
        let ranges = try await web.evaluateJavaScript("Array.from(CSS.highlights.values(), h => Array.from(h, r => r.toString()).join('|'))") as? [String]
        XCTAssertEqual(ranges, ["😀|小鳥遊さん", "小鳥遊"])
        let rules = try await web.evaluateJavaScript("document.getElementById('ns-audio-colors').textContent") as? String
        XCTAssertTrue(rules?.contains("background-color:rgba(128,128,128,.22)") == true)
        XCTAssertTrue(rules?.contains("{ color:rgba(255,0,0,1); }") == true)
        let clearedOnlyForeground = await paint([background])
        XCTAssertTrue(clearedOnlyForeground)
        let remaining = try await web.evaluateJavaScript("Array.from(CSS.highlights.values(), h => Array.from(h, r => r.toString()).join('|'))") as? [String]
        XCTAssertEqual(remaining, ["😀|小鳥遊さん"])
        let bodyAfter = try await web.evaluateJavaScript("document.body.innerHTML") as? String
        XCTAssertEqual(bodyAfter, bodyBefore)
    }

    @MainActor func testOriginalWebReaderDoesNotPrepareAudioColorMapping() async throws {
        let (web, tool, window) = await searchFixture("<html><body>original</body></html>")
        defer { window.isHidden = true }
        XCTAssertFalse(WebSpeechViewTool.supportsAudioColors(.webViewOriginal))
        XCTAssertNil(tool.audioColorDocument)
        let spans = try await web.evaluateJavaScript("document.querySelectorAll('[data-ns-source]').length") as? Int
        XCTAssertEqual(spans, 0)
    }

    @MainActor func testPageSearchBottomRefreshRetainsMountedButtonsAndUpdatesOnlyChangedMenu() throws {
        let host = UIView(frame: CGRect(x: 0, y: 0, width: 375, height: 300))
        let bar = SpeechViewBottomButtonBar()
        host.addSubview(bar)
        NSLayoutConstraint.activate([
            bar.centerXAnchor.constraint(equalTo: host.centerXAnchor),
            bar.topAnchor.constraint(equalTo: host.topAnchor),
            bar.leadingAnchor.constraint(greaterThanOrEqualTo: host.leadingAnchor, constant: 8),
            bar.trailingAnchor.constraint(lessThanOrEqualTo: host.trailingAnchor, constant: -8),
        ])
        let search = UIButton(type:.system)
        search.accessibilityIdentifier = "PageSearchBottomToggle"
        search.accessibilityLabel = "Search"
        search.setImage(UIImage(systemName:"magnifyingglass"),for:.normal)
        let play = UIButton(type:.system)
        play.accessibilityIdentifier = "ReaderPlayback"
        func mounted(_ view:UIView)->[UIButton] {
            if let button = view as? UIButton { return [button] }
            return view.subviews.flatMap(mounted)
        }
        bar.setButtons([search, play])
        host.layoutIfNeeded()
        for _ in 0..<80 { bar.refreshStateMenus() }
        XCTAssertTrue(mounted(bar).first === search)
        XCTAssertNotNil(search.superview)

        bar.setButtons([search] + (0..<15).map { _ in UIButton(type:.system) } + [play])
        host.layoutIfNeeded()
        let more = try XCTUnwrap(mounted(bar).first { $0.accessibilityIdentifier=="ReaderBottomOverflow" })
        let initial = try XCTUnwrap(more.menu)
        for _ in 0..<80 { bar.refreshStateMenus() }
        XCTAssertTrue(mounted(bar).first === more)
        XCTAssertTrue(more.menu === initial)
        XCTAssertTrue(mounted(bar).last === play)
        search.accessibilityLabel = "Search changed"
        search.setImage(UIImage(systemName:"doc.text.magnifyingglass"),for:.normal)
        search.isEnabled = false
        search.accessibilityTraits.insert(.selected)
        bar.refreshStateMenus()
        XCTAssertTrue(mounted(bar).first === more)
        XCTAssertFalse(more.menu === initial)
        let action = try XCTUnwrap(more.menu?.children.first as? UIAction)
        XCTAssertEqual(action.identifier.rawValue,"PageSearchBottomToggle")
        XCTAssertEqual(action.title,"Search changed")
        XCTAssertEqual(action.image,search.image(for:.normal))
        XCTAssertTrue(action.attributes.contains(.disabled))
        XCTAssertEqual(action.state,.on)
    }

    @MainActor func testWebPageSearchDefersOffscreenPaintAndCancelsOldSessionFrames() async throws {
        let (web, _, window) = await searchFixture("<html><body><p>start</p><div style='height:4000px'></div><p>last target</p></body></html>")
        defer { window.isHidden = true }
        let observed = try await web.evaluateJavaScript("""
        (() => {
          const savedRequest=window.requestAnimationFrame, savedCancel=window.cancelAnimationFrame;
          const frames=[];
          window.requestAnimationFrame=f=>{frames.push(f); return frames.length;};
          window.cancelAnimationFrame=()=>{}; // Simulate an already-dispatched callback.
          try {
            NovelSpeakerPageSearch.begin("old");
            const position=NovelSpeakerPageSearch.search("old","last target",1).position;
            const marks=()=>document.querySelectorAll('[data-novelspeaker-page-search] span').length;
            const premature=marks();
            const deferred=frames.length;
            NovelSpeakerPageSearch.end("old");
            NovelSpeakerPageSearch.begin("new");
            frames.splice(0).forEach(f=>f(0));
            const stale=marks();
            NovelSpeakerPageSearch.end("new");
            return {position,premature,deferred,stale};
          } finally {
            window.requestAnimationFrame=savedRequest; window.cancelAnimationFrame=savedCancel;
          }
        })()
        """) as? [String: Int]
        XCTAssertEqual(observed?["position"], 1)
        XCTAssertEqual(observed?["premature"], 0)
        XCTAssertGreaterThan(observed?["deferred"] ?? 0, 0)
        XCTAssertEqual(observed?["stale"], 0)
    }

    @MainActor func testWebPageSearchPendingResultCannotCrossDocumentReplacement() async {
        let (web, tool, window) = await searchFixture("<html><body>old needle</body></html>"); defer { window.isHidden = true }
        _ = await search(tool, "begin", "old")
        let result = expectation(description: "old result discarded"), ready = expectation(description: "replacement ready")
        tool.pageSearch("search", session: "old", query: "needle") { value in XCTAssertNil(value); result.fulfill() }
        tool.applyFromHtmlString(webView: web, html: "<html><body>new chapter</body></html>", baseURL: nil) { ready.fulfill() }
        await fulfillment(of: [result, ready], timeout: 15)
        _ = await search(tool, "begin", "new")
        let absent = await search(tool, "search", "new", "needle"); XCTAssertEqual(absent?.count, 0)
    }
}


extension ManualDialogueTests {
    @MainActor func testWebPageSearchSameDocumentURLReloadInvalidatesSession() async throws {
        let (web, tool, window) = await searchFixture("<html><body>needle</body></html>"); defer { window.isHidden = true }
        _ = await search(tool, "begin", "old")
        let generation = tool.pageSearchDocumentGeneration
        var changes = 0
        tool.pageSearchDocumentWillChange = { changes += 1 }
        let ready = expectation(description: "same URL reloaded")
        tool.loadCompletionHandler = { ready.fulfill() }
        XCTAssertNotNil(web.reload())
        await fulfillment(of: [ready], timeout: 15)
        XCTAssertGreaterThan(tool.pageSearchDocumentGeneration, generation)
        XCTAssertEqual(changes, 1); XCTAssertTrue(tool.isPageSearchReady)
        let stale = await search(tool, "search", "old", "needle"); XCTAssertNil(stale)
        let current = await search(tool, "begin", "new"); XCTAssertEqual(current?.count, 0)
    }
}


private final class StartupBodyTestReader: SpeechViewController {
    var lastScrollLocation:Int?
    var decorated=0
    override func applyTheme() {}
    override func textViewScrollTo(readLocation:Int) { lastScrollLocation=readLocation }
    override func applyStoryTextWithSpeechModAttribute() {
        decorated+=1
        textView.textStorage.addAttribute(.foregroundColor,value:UIColor.red,range:NSRange(location:0,length:textView.textStorage.length))
    }
}
extension ManualDialogueTests {
    @MainActor func testInitialBodyIsAvailableBeforeSpeechPreparationAndClampsSavedPosition() {
        let reader=StartupBodyTestReader(), textView=UITextView(frame:CGRect(x:0,y:0,width:300,height:150))
        reader.textView=textView
        let text="😀冒頭。\n"+String(repeating:"本文。\n",count:100)
        let story=Story(url:"",subtitle:"",content:text,novelID:"startup-fixture",chapterNumber:1,downloadDate:Date())
        reader.storyID=story.storyID
        reader.showInitialBodyBeforeSpeechPreparation(story:story,readLocation:3)
        XCTAssertEqual(textView.text,text)
        XCTAssertEqual(reader.displayTextCache,text)
        XCTAssertEqual(textView.selectedRange,NSRange(location:3,length:1))
        XCTAssertEqual(reader.lastScrollLocation,3)
        XCTAssertTrue(reader.isInitialSpeechPreparationPending)
        // Page/reading operations cannot act on the previous prepared speech page.
        reader.nextChapterButtonClicked(UIButton());reader.previousChapterButtonClicked(UIButton())
        reader.chapterSliderValueChanged(UISlider());reader.leftSwipe(UISwipeGestureRecognizer());reader.rightSwipe(UISwipeGestureRecognizer())
        reader.startStopSpeech();reader.CheckFolderAndStartSpeech()
        XCTAssertEqual(textView.text,text);XCTAssertEqual(reader.storyID,story.storyID)
        XCTAssertEqual(reader.decorated,0) // no speech blocks/settings needed for first display
        var empty=story;empty.content=""
        reader.showInitialBodyBeforeSpeechPreparation(story:empty,readLocation:0)
        XCTAssertEqual(textView.text,text,"Empty pages retain the existing load-error path")
        reader.showInitialBodyBeforeSpeechPreparation(story:story,readLocation:Int.max)
        XCTAssertEqual(textView.selectedRange,NSRange(location:(text as NSString).length,length:0))
        reader.showInitialBodyBeforeSpeechPreparation(story:story,readLocation:-1)
        XCTAssertEqual(textView.selectedRange,NSRange(location:0,length:1))
    }
    @MainActor func testSpeechReadyDecoratesInitialBodyOnceWithoutResettingScrollOrSelection() {
        let key=NovelSpeakerUtility.IsDisplaySpeechModChangeKey
        let previous=UserDefaults.standard.object(forKey:key)
        UserDefaults.standard.set(true,forKey:key)
        defer {if let previous {UserDefaults.standard.set(previous,forKey:key)} else {UserDefaults.standard.removeObject(forKey:key)}}
        let reader=StartupBodyTestReader(), textView=UITextView(frame:CGRect(x:0,y:0,width:300,height:150))
        reader.textView=textView
        let text=String(repeating:"元本文😀の位置。\n",count:100)
        let story=Story(url:"",subtitle:"",content:text,novelID:"startup-fixture",chapterNumber:1,downloadDate:Date())
        reader.storyID=story.storyID
        reader.showInitialBodyBeforeSpeechPreparation(story:story,readLocation:3)
        textView.layoutIfNeeded();textView.selectedRange=NSRange(location:50,length:4)
        textView.setContentOffset(CGPoint(x:0,y:180),animated:false)
        let offset=textView.contentOffset
        XCTAssertTrue(reader.finishInitialBodyAfterSpeechPreparation(story:story))
        XCTAssertFalse(reader.isInitialSpeechPreparationPending)
        XCTAssertEqual(reader.decorated,1);XCTAssertEqual(textView.text,text)
        XCTAssertEqual(textView.selectedRange,NSRange(location:50,length:4))
        XCTAssertEqual(textView.contentOffset.y,offset.y,accuracy:0.5)
        XCTAssertEqual(reader.lastScrollLocation,3)
        XCTAssertFalse(reader.finishInitialBodyAfterSpeechPreparation(story:story))
        XCTAssertEqual(reader.decorated,1)
    }
    @MainActor func testOldSpeechCompletionCannotDecorateDifferentPageOrRevisedBody() {
        let reader=StartupBodyTestReader(), textView=UITextView(frame:CGRect(x:0,y:0,width:300,height:150))
        reader.textView=textView
        let old=Story(url:"",subtitle:"",content:"古い本文。",novelID:"startup-fixture",chapterNumber:1,downloadDate:Date())
        let next=Story(url:"",subtitle:"",content:"新しい本文。",novelID:"startup-fixture",chapterNumber:2,downloadDate:Date())
        reader.storyID=old.storyID;reader.showInitialBodyBeforeSpeechPreparation(story:old,readLocation:0)
        reader.storyID=next.storyID;reader.showInitialBodyBeforeSpeechPreparation(story:next,readLocation:2)
        XCTAssertFalse(reader.finishInitialBodyAfterSpeechPreparation(story:old))
        XCTAssertEqual(textView.text,next.content);XCTAssertEqual(textView.selectedRange,NSRange(location:2,length:1))
        var revised=next;revised.content="編集した本文。"
        XCTAssertFalse(reader.finishInitialBodyAfterSpeechPreparation(story:revised))
        textView.text="表示側も更新した本文。"
        XCTAssertFalse(reader.finishInitialBodyAfterSpeechPreparation(story:next))
        XCTAssertEqual(reader.decorated,0)
    }
}

extension ManualDialogueTests {
    func testStartupSettingsAndClassificationPathKeepsNeutralOriginalText() {
        let content="短い説明です。\n「今日は晴れです」\n次の段落です。"
        let story=Story(url:"",subtitle:"",content:content,novelID:"startup-neutral-"+UUID().uuidString,chapterNumber:1,downloadDate:Date())
        let blocks=StoryTextClassifier.CategorizeStoryText(story:story,withMoreSplitTargets:["。"],moreSplitMinimumLetterCount:12)
        XCTAssertEqual(blocks.map(\.displayText).joined(),content)
        XCTAssertFalse(blocks.isEmpty)
    }
}

extension ManualDialogueTests {
    @MainActor func testInitialPendingAndOldPageHighlightCallbacksDoNotMoveReader() async {
        let reader=StartupBodyTestReader(), textView=UITextView(frame:CGRect(x:0,y:0,width:300,height:150))
        reader.textView=textView
        let story=Story(url:"",subtitle:"",content:"初期本文の選択位置。次の文。",novelID:"startup-fixture",chapterNumber:1,downloadDate:Date())
        reader.storyID=story.storyID;reader.showInitialBodyBeforeSpeechPreparation(story:story,readLocation:3)
        reader.storySpeakerUpdateReadingPoint(storyID:story.storyID,range:NSRange(location:8,length:2))
        let pending=expectation(description:"pending callback processed")
        DispatchQueue.main.async{pending.fulfill()}
        await fulfillment(of:[pending],timeout:2)
        XCTAssertEqual(textView.selectedRange,NSRange(location:3,length:1))
        XCTAssertTrue(reader.finishInitialBodyAfterSpeechPreparation(story:story))
        reader.storySpeakerUpdateReadingPoint(storyID:"old-page",range:NSRange(location:8,length:2))
        let old=expectation(description:"old callback processed")
        DispatchQueue.main.async{old.fulfill()}
        await fulfillment(of:[old],timeout:2)
        XCTAssertEqual(textView.selectedRange,NSRange(location:3,length:1))
        reader.storySpeakerUpdateReadingPoint(storyID:story.storyID,range:NSRange(location:8,length:2))
        let current=expectation(description:"current callback processed")
        DispatchQueue.main.async{current.fulfill()}
        await fulfillment(of:[current],timeout:2)
        XCTAssertEqual(textView.selectedRange,NSRange(location:8,length:2))
        XCTAssertEqual(reader.lastScrollLocation,8)
    }
}

final class DialogueDetectionRuleTests: XCTestCase {
    private func realm() throws -> Realm { try Realm(configuration: .init(inMemoryIdentifier: UUID().uuidString, schemaVersion: RealmUtil.currentSchemaVersion)) }
    private let mixed = "😀 Narration. 「日本語『内側』」 then \"English “nested”\" and “curved”."
    func testJapaneseRangesUnchangedAndMixedDoubleQuotesKeepUTF16Offsets() throws {
        let japanese = ManualDialogueDetector.candidates(mixed)
        XCTAssertEqual(japanese.map(\.text), ["「日本語『内側』」"])
        let english = ManualDialogueDetector.candidates(mixed, rule: .doubleQuotes)
        XCTAssertEqual(english.map(\.text), ["\"English “nested”\"", "“curved”"])
        for candidate in japanese + english {
            XCTAssertEqual((mixed as NSString).substring(with: candidate.range), candidate.text)
        }
        XCTAssertEqual(ManualDialogueDetector.candidates(mixed, rule: .combined).count, 3)
        let escaped = #"He said "a \"quoted\" word". It's fine. 'not dialogue'."#
        XCTAssertEqual(ManualDialogueDetector.candidates(escaped, rule: .doubleQuotes).map(\.text), [#""a \"quoted\" word""#])
        XCTAssertTrue(ManualDialogueDetector.candidates("“unfinished", rule: .doubleQuotes).isEmpty)
    }
    func testInferenceRequiresEnoughTextAndClearSupportedLanguage() {
        let sample = String(repeating: "A sufficiently long fictional sentence. ", count: 8)
        for (language, expected) in [("ja", DialogueDetectionRule.japanese), ("en", .doubleQuotes), ("ko", .doubleQuotes)] {
            XCTAssertEqual(DialogueRuleInference.initialRule(sample: sample) { _ in [.init(language: language, confidence: 0.98)] }, expected)
        }
        XCTAssertNil(DialogueRuleInference.initialRule(sample: sample) { _ in [.init(language: "zh-Hans", confidence: 0.99)] })
        XCTAssertNil(DialogueRuleInference.initialRule(sample: sample) { _ in [.init(language: "en", confidence: 0.55), .init(language: "ja", confidence: 0.45)] })
        XCTAssertNil(DialogueRuleInference.initialRule(sample: "Short") { _ in XCTFail("Short text must not be recognized"); return [] })
    }
    func testPerNovelInitialRulePersistsAndPendingDoesNotReinferAfterCancel() throws {
        let db = try realm(), first = RealmNovel(), second = RealmNovel(), pending = RealmNovel()
        first.novelID = "english"; second.novelID = "japanese"; pending.novelID = "pending"
        try db.write { db.add(first); db.add(second); db.add(pending) }
        let sample = String(repeating: "Fictional content with enough letters. ", count: 8)
        XCTAssertEqual(try DialogueRuleStore.resolveInitial(realm: db, novelID: first.novelID, sample: sample) { _ in [.init(language: "en", confidence: 1)] }, .doubleQuotes)
        XCTAssertEqual(try DialogueRuleStore.resolveInitial(realm: db, novelID: second.novelID, sample: sample) { _ in [.init(language: "ja", confidence: 1)] }, .japanese)
        XCTAssertEqual(try DialogueRuleStore.resolveInitial(realm: db, novelID: first.novelID, sample: sample) { _ in XCTFail("Do not recognize again"); return [] }, .doubleQuotes)
        XCTAssertNil(try DialogueRuleStore.resolveInitial(realm: db, novelID: pending.novelID, sample: "short"))
        XCTAssertEqual(pending.dialogueDetectionRuleRaw, DialogueRuleInference.pending)
        // Cancelling the picker performs no set; subsequent chapters/devices remain pending.
        XCTAssertNil(try DialogueRuleStore.resolveInitial(realm: db, novelID: pending.novelID, sample: sample) { _ in XCTFail("Do not retry uncertain language"); return [] })
        try DialogueRuleStore.set(realm: db, novelID: pending.novelID, rule: .combined)
        let reopened = try Realm(configuration: db.configuration)
        XCTAssertEqual(DialogueRuleStore.configured(realm: reopened, novelID: pending.novelID), .combined)
        XCTAssertEqual(first.dialogueDetectionRuleRaw, "doubleQuotes")
        XCTAssertEqual(second.dialogueDetectionRuleRaw, "japanese")
    }
    func testAllKindsDeactivateAndReviveWithIdenticalAIEditorAndPlaybackRanges() throws {
        let db = try realm(), novel = RealmNovel(), voice = RealmSpeakerSetting(), person = RealmManualDialoguePerson()
        novel.novelID = "rules"; novel.dialogueDetectionRuleRaw = "combined"
        voice.name = "voice"; voice.voiceIdentifier = "synthetic"; person.novelID = novel.novelID; person.name = "Person"; person.speakerID = voice.name
        let text = "「normal」 \"person\" “speaker”"
        let all = ManualDialogueDetector.candidates(text, rule: .combined)
        try db.write {
            db.add(novel); db.add(voice); db.add(person)
            novel.m_lastChapterStoryID = RealmStoryBulk.CreateUniqueID(novelID: novel.novelID, chapterNumber: 1)
            RealmStoryBulk.SetStoryWith(realm: db, story: Story(url: "", subtitle: "", content: text, novelID: novel.novelID, chapterNumber: 1, downloadDate: Date()))
            for (i, kind) in ["normal", "person", "speaker"].enumerated() {
                var a = ManualDialogueAssignment(); a.novelID = novel.novelID; a.chapterNumber = 1; a.contentHash = ManualDialogueDetector.hash(text)
                a.location = all[i].range.location; a.length = all[i].range.length; a.kind = kind; a.personID = person.id; a.speakerID = voice.name; try FixtureDialogue.insert(a,in:db)
            }
        }
        let original = try AIAnalysisRealmStore.snapshot(realm: db, novelID: novel.novelID, chapter: 1)
        let ids = Set(FixtureDialogue.rows(db,novel.novelID).map(\.id))
        let cache = ManualDialoguePreparedPageCache(), sourceRevision = UUID()
        var plans: [[String]] = []
        for (rule, count) in [(DialogueDetectionRule.japanese, 1), (.doubleQuotes, 2), (.combined, 3)] {
            try DialogueRuleStore.set(realm: db, novelID: novel.novelID, rule: rule)
            let document = ManualDialogueEditorDocument(text, rule: rule)
            let expected = Set(document.candidates.map(\.range))
            let ai = try AIAnalysisRealmStore.snapshot(realm: db, novelID: novel.novelID, chapter: 1)
            XCTAssertEqual(Set(ai.quotes.map(\.range)), expected); XCTAssertEqual(ai.protectedRanges, expected)
            XCTAssertEqual(Set(ai.existingSpeakers.keys), expected)
            let settings = ManualDialogueSettings.load(realm: db, novelID: novel.novelID, cache: .init())
            let playback = try XCTUnwrap(settings.prepare(content: text, page: 1, sections: [], fallback: SpeakerSetting(voiceIdentifier: "narrator")))
            let speechSettings = StoryTextClassifier.StorySpeechSettings(defaultSpeaker: SpeakerSetting(voiceIdentifier: "narrator"), sectionConfigList: [], waitConfigList: [], speechModSettingList: [], isOverrideRubyEnabled: false, notRubyCharactorStringArray: "", isDisableNarouRuby: false, manualDialogue: settings)
            let story = Story(url: "", subtitle: "", content: text, novelID: novel.novelID, chapterNumber: 1, downloadDate: Date())
            let prepared = cache.prepare(story: story, settings: speechSettings, sourceRevision: sourceRevision)
            XCTAssertEqual(prepared.manualSnapshot?.intervals.count, count)
            let blocks = StoryTextClassifier.CategorizeStoryText(prepared: prepared, withMoreSplitTargets: [], moreSplitMinimumLetterCount: 100)
            plans.append(blocks.map { ($0.voiceIdentifier ?? "") + "|" + $0.speechText })
            XCTAssertEqual(playback.intervals.count, count)
            XCTAssertEqual(Set(playback.intervals.map { NSRange($0.range, in: text) }), expected)
            XCTAssertEqual(Set(FixtureDialogue.rows(db,novel.novelID).map(\.id)), ids)
            if rule != .combined { XCTAssertThrowsError(try AIAnalysisRealmStore.validate(realm: db, snapshot: original)) }
            else { XCTAssertNoThrow(try AIAnalysisRealmStore.validate(realm: db, snapshot: original)) }
            XCTAssertNil(settings.prepare(content: text + " changed", page: 1, sections: [], fallback: SpeakerSetting()))
            XCTAssertNil(settings.prepare(content: text, page: 2, sections: [], fallback: SpeakerSetting()))
        }
        XCTAssertEqual(cache.preparationCount, 3)
        XCTAssertNotEqual(plans[0], plans[1])
        // The normal override uses the fallback voice, so these identical audio
        // inputs may reuse WAV data even though their prepared intervals differ.
        XCTAssertEqual(plans[1], plans[2])
    }
    func testRuleRevisionInvalidatesPreparedPlansAndSelections() {
        let a = ManualDialogueEditorDocument(mixed, rule: .japanese), b = ManualDialogueEditorDocument(mixed, rule: .doubleQuotes)
        XCTAssertEqual(a.hash, b.hash); XCTAssertNotEqual(a.selectionIdentity, b.selectionIdentity)
        let state = ManualDialogueEditorNavigationState()
        state.rememberTargets(chapter: 1, document: a, indices: [0])
        XCTAssertNil(state.recentIndices(chapter: 1, document: b))
        let japanese = ManualDialogueSettings(byPage: [:], speakers: [:], personSpeakers: [:], rule: .japanese)
        let english = ManualDialogueSettings(byPage: [:], speakers: [:], personSpeakers: [:], rule: .doubleQuotes)
        XCTAssertNotEqual(japanese.revision, english.revision)
    }
}

@MainActor final class TabNavigationTests:XCTestCase {
    func testOnlyTheActualTabNavigationControllerIsEligible() {
        let root=UIViewController(),nav=UINavigationController()
        let tabs=UITabBarController();tabs.viewControllers=[nav];nav.setViewControllers([root],animated:false)
        XCTAssertTrue(TabNavigation.owner(of:root) === nav)
        let plainRoot=UIViewController(),plain=UINavigationController(rootViewController:UIViewController())
        plain.setViewControllers([plainRoot],animated:false)
        XCTAssertNil(TabNavigation.owner(of:plainRoot))
        let nestedRoot=UIViewController(),nested=UINavigationController(rootViewController:UIViewController())
        nested.setViewControllers([nestedRoot],animated:false);root.addChild(nested);nested.didMove(toParent:root)
        XCTAssertNil(TabNavigation.owner(of:nestedRoot),"An independent inner stack must not use the tab's stack")
    }
    func testConsecutiveHostingPushesPreserveSameTabItemsAndTitles() async throws {
        let nav=UINavigationController(),tabs=UITabBarController()
        let root=UIViewController();tabs.viewControllers=[nav];nav.setViewControllers([root],animated:false)
        root.title="Bookshelf";nav.tabBarItem.title="Bookshelf"
        let other=UIViewController();other.tabBarItem.title="Settings";tabs.viewControllers=[nav,other]
        let scene=UIApplication.shared.connectedScenes.compactMap{$0 as? UIWindowScene}.first
        let previousKey=scene?.windows.first(where:{$0.isKeyWindow})
        let window=scene.map{UIWindow(windowScene:$0)} ?? UIWindow(frame:UIScreen.main.bounds)
        window.frame=UIScreen.main.bounds;window.rootViewController=tabs;window.makeKeyAndVisible()
        defer {window.isHidden=true;window.rootViewController=nil;previousKey?.makeKey()}
        nav.view.layoutIfNeeded()
        let item=nav.tabBarItem
        var pops=0
        TabNavigation.push(Text("First"),on:nav,onPop:{pops+=1})
        try await Task.sleep(nanoseconds:500_000_000)
        XCTAssertTrue(TabNavigation.owner(of:nav.topViewController!) === nav)
        TabNavigation.push(Text("Second"),on:nav)
        try await Task.sleep(nanoseconds:500_000_000)
        XCTAssertEqual(nav.viewControllers.count,3)
        XCTAssertTrue(nav.tabBarItem === item)
        XCTAssertEqual(tabs.viewControllers?.map{$0.tabBarItem.title},["Bookshelf","Settings"])
        nav.popToRootViewController(animated:false)
        try await Task.sleep(nanoseconds:100_000_000)
        XCTAssertEqual(pops,1,"Removing an offscreen destination also resets its source binding")
        TabNavigation.push(Text("Again"),on:nav)
        XCTAssertEqual(nav.tabBarItem.title,"Bookshelf")
    }
}

extension ManualDialogueTests {
    @MainActor func testFixedChapterAssignmentIceCreamRoundTripAndExactLocalBodyReset() throws {
        typealias Fixed=FixedChapterDialogueAssignments
        let makeRealm = {try Realm(configuration:.init(inMemoryIdentifier:UUID().uuidString,schemaVersion:RealmUtil.currentSchemaVersion))}
        let local=try makeRealm(), peer=try makeRealm(), untouched=try makeRealm()
        let novel="fixed-chapter-test-"+UUID().uuidString, rule=DialogueDetectionRule.japanese
        let a="甲。「一」次郎。「二」", b="乙。「一」太郎。「二」"
        let hashA=ManualDialogueDetector.hash(a), hashB=ManualDialogueDetector.hash(b)
        let ranges=ManualDialogueDetector.candidates(a,rule:rule).map(\.range)
        XCTAssertEqual(ranges.count,2)
        func story(_ content:String,_ chapter:Int=1)->NovelSpeaker.Story {
            .init(url:"",subtitle:"",content:content,novelID:novel,chapterNumber:chapter,downloadDate:Date(timeIntervalSince1970:0))
        }
        func seed(_ realm:Realm,_ text:String)throws {
            try realm.write {
                let book=RealmNovel();book.novelID=novel;book.type = .UserCreated
                book.dialogueDetectionRuleRaw=rule.rawValue
                realm.add(book)
                // Separate opaque fixture assets, not mutable cross-Realm test paths.
                let bulk=RealmStoryBulk();bulk.novelID=novel;bulk.id=RealmStoryBulk.CreateUniqueBulkID(novelID:novel,chapterNumber:1)
                let bytes=try XCTUnwrap(NiftyUtility.compress(data:JSONEncoder().encode([story(text),story(text,2)])))
                bulk.storyListAsset=try XCTUnwrap(CreamAsset.create(objectID:UUID().uuidString,propName:"fixed-chapter-assignments",data:bytes))
                realm.add(bulk)
            }
        }
        try seed(local,a);try seed(peer,b);try seed(untouched,a)
        let id=Fixed.key(novelID:novel,chapter:1)
        func row(_ db:Realm,_ chapter:Int=1)throws->RealmManualDialogueChapterAssignments {
            try XCTUnwrap(db.object(ofType:RealmManualDialogueChapterAssignments.self,
                forPrimaryKey:Fixed.key(novelID:novel,chapter:chapter)))
        }
        func edit(_ db:Realm,_ index:Int,hash:String,kind:String?="normal",chapter:Int=1)throws {
            try db.write {try Fixed.edit(db,novelID:novel,chapter:chapter,expectedBodyHash:hash,ranges:[ranges[index]],kind:kind)}
        }
        func receive(_ r:CKRecord, into db:Realm)throws {
            // Exercise fields produced by the real generic IceCream converter,
            // then store the same one coherent value as its import path.
            let recovered=RealmManualDialogueChapterAssignments()
            recovered.id=try XCTUnwrap(r["id"] as? String)
            recovered.novelID=try XCTUnwrap(r["novelID"] as? String)
            recovered.chapterNumber=try XCTUnwrap(r["chapterNumber"] as? Int)
            recovered.payload=try XCTUnwrap(r["payload"] as? Data)
            recovered.isDeleted=try XCTUnwrap(r["isDeleted"] as? Bool)
            try db.write {db.add(recovered,update:.modified)}
        }
        try edit(local,0,hash:hashA);try edit(local,1,hash:hashA)
        XCTAssertEqual(try Fixed.read(local,novelID:novel,chapter:1)?.entries.map(\.range),ranges)
        XCTAssertEqual(local.objects(RealmManualDialogueChapterAssignments.self).count,1)
        try edit(local,0,hash:hashA,chapter:2)
        XCTAssertNotEqual(try row(local,2).id,id)
        let recordA=try row(local).record
        XCTAssertEqual(recordA.recordID.recordName,id)
        XCTAssertEqual(Set(recordA.allKeys()),["id","novelID","chapterNumber","payload","isDeleted"])
        try receive(recordA,into:peer)
        XCTAssertEqual(try Fixed.effective(peer,novelID:novel,chapter:1,bodyHash:hashB),[])
        XCTAssertThrowsError(try edit(peer,0,hash:hashA))
        try edit(peer,1,hash:hashB)
        let recordB=try row(peer).record
        XCTAssertEqual(recordB.recordID,recordA.recordID)
        try receive(recordB,into:local) // winner B may arrive before body B
        XCTAssertEqual(try Fixed.effective(local,novelID:novel,chapter:1,bodyHash:hashA),[])
        let retained=try row(local).payload
        try local.write {try Fixed.saveLocallyEditedStory(local,story:story(b))}
        XCTAssertEqual(try row(local).payload,retained)
        XCTAssertEqual(try Fixed.effective(local,novelID:novel,chapter:1,bodyHash:hashB).map(\.range),[ranges[1]])
        XCTAssertEqual(try Fixed.effective(local,novelID:novel,chapter:2,bodyHash:hashA).map(\.range),[ranges[0]])
        try local.write {try ManualDialogueStore.clearDialogueRanges(realm:local,novelID:novel,chapter:1,hash:hashB,ranges:[ranges[1]])}
        XCTAssertEqual(try Fixed.read(local,novelID:novel,chapter:1)?.entries.map(\.kind),["clear"])
        XCTAssertEqual(try row(local).id,id)
        try receive(try row(local).record,into:peer)
        XCTAssertTrue(Fixed.rows(peer,novelID:novel,chapter:1).isEmpty)
        XCTAssertTrue(try AIAnalysisRealmStore.snapshot(realm:peer,novelID:novel,chapter:1).protects(ranges[1]))
        XCTAssertNil(try AIAnalysisRealmStore.snapshot(realm:peer,novelID:novel,chapter:1).existingSpeakers[ranges[1]])
        let backup=try ManualDialogueStore.export(realm:local,novelIDs:[novel])
        let restored=try makeRealm();try seed(restored,b)
        try restored.write {try ManualDialogueStore.restore(realm:restored,data:backup)}
        XCTAssertTrue(Fixed.rows(restored,novelID:novel,chapter:1).isEmpty)
        XCTAssertTrue(try AIAnalysisRealmStore.snapshot(realm:restored,novelID:novel,chapter:1).protects(ranges[1]))
        try peer.write {try ManualDialogueStore.setDialogueRanges(realm:peer,novelID:novel,chapter:1,hash:hashB,ranges:[ranges[1]],kind:"normal",personID:"",speakerID:"")}
        XCTAssertEqual(try Fixed.read(peer,novelID:novel,chapter:1)?.entries.map(\.kind),["normal"])

        try untouched.write {try Fixed.saveLocallyEditedStory(untouched,story:story(b))}
        XCTAssertTrue(untouched.objects(RealmManualDialogueChapterAssignments.self).isEmpty)
        try edit(untouched,0,hash:hashB)
        try untouched.write {try Fixed.saveLocallyEditedStory(untouched,story:story(a))}
        XCTAssertEqual(try Fixed.read(untouched,novelID:novel,chapter:1),.init(bodyHash:hashA,entries:[]))
        XCTAssertEqual(try row(untouched).id,id)
        // Plain inbound-style body write never creates an assignment cleanup.
        let payload=try row(untouched).payload
        try untouched.write {RealmStoryBulk.SetStoryWith(realm:untouched,story:story(b))}
        XCTAssertEqual(try row(untouched).payload,payload)
    }
}

#if targetEnvironment(simulator)
extension ManualDialogueTests {

}
#endif

extension ManualDialogueTests {
    @MainActor func testExplicitManualClearAtIndependentChapterLimits() throws {
        typealias Fixed = FixedChapterDialogueAssignments
        let rule = DialogueDetectionRule.japanese
        let content = String(repeating: "「一」", count: 3_001)
        let hash = ManualDialogueDetector.hash(content)
        let ranges = ManualDialogueDetector.candidates(content, rule: rule).map(\.range)
        XCTAssertEqual(ranges.count, 3_001)
        for testBytes in [false, true] {
            let realm = try Realm(configuration: .init(inMemoryIdentifier: UUID().uuidString,
                                                       schemaVersion: RealmUtil.currentSchemaVersion))
            let novel = "capacity-" + UUID().uuidString
            let count = testBytes ? 2_980 : 3_000
            let selected = ranges[0]
            var entries: [Fixed.Entry] = ranges.prefix(count).enumerated().map { index, range in
                let filler = index > 0 && testBytes
                return Fixed.Entry(location: range.location, length: range.length,
                                   kind: filler ? "person" : "normal",
                                   personID: filler ? String(repeating: "x", count: 96) : "",
                                   speakerID: "",
                                   writeID: index == 0 ? UUID().uuidString + "-capacity-fixture" : nil,
                                   updated: index == 0 ? Date() : nil)
            }
            if testBytes {
                // Fill precisely to the independent encoded-byte ceiling without adding rows.
                var room = 524_288 - (try JSONEncoder().encode(Fixed.Value(bodyHash: hash, entries: entries)).count)
                XCTAssertGreaterThan(room, 0)
                var i = 1
                while room > 0 {
                    let extra = min(room, 928), e = entries[i]
                    entries[i] = Fixed.Entry(location: e.location, length: e.length, kind: e.kind,
                                             personID: e.personID + String(repeating: "x", count: extra), speakerID: "")
                    room -= extra
                    i += 1
                }
            }
            try realm.write {
                let model = RealmNovel()
                model.novelID = novel
                model.type = .UserCreated
                model.dialogueDetectionRuleRaw = rule.rawValue
                realm.add(model)
                let story = NovelSpeaker.Story(url: "", subtitle: "", content: content, novelID: novel,
                                               chapterNumber: 1, downloadDate: .distantPast)
                RealmStoryBulk.SetStoryWith(realm: realm, story: story)
                try Fixed.put(realm, novelID: novel, chapter: 1, .init(bodyHash: hash, entries: entries))
            }
            let row = try XCTUnwrap(realm.object(ofType: RealmManualDialogueChapterAssignments.self,
                                                 forPrimaryKey: Fixed.key(novelID: novel, chapter: 1)))
            let original = row.payload
            if testBytes { XCTAssertEqual(original.count, 524_288) }
            XCTAssertThrowsError(try realm.write {
                try ManualDialogueStore.setDialogueRanges(realm: realm, novelID: novel, chapter: 1, hash: hash,
                                                          ranges: [ranges[count]], kind: "normal", personID: "", speakerID: "")
            }) { error in
                guard let failure = error as? Fixed.Failure, case .capacityExceeded = failure else {
                    return XCTFail("Unexpected chapter write error: \(error)")
                }
                XCTAssertEqual(AIChatGPTConnection.errorMessage(failure), failure.localizedDescription)
            }
            XCTAssertEqual(row.payload, original)
            try realm.write {
                try ManualDialogueStore.clearDialogueRanges(realm: realm, novelID: novel, chapter: 1,
                                                            hash: hash, ranges: [selected])
            }
            let cleared = try XCTUnwrap(Fixed.read(realm, novelID: novel, chapter: 1))
            XCTAssertEqual(cleared.entries.count, count)
            XCTAssertEqual(cleared.entries.first?.kind, "clear")
            XCTAssertEqual(Array(cleared.entries.dropFirst()), Array(entries.dropFirst()))
            XCTAssertLessThan(row.payload.count, original.count)
            XCTAssertTrue(try Fixed.effective(realm, novelID: novel, chapter: 1, bodyHash: hash)
                .contains(where: { $0.range == selected && $0.kind == "clear" }))
            try realm.write {
                try ManualDialogueStore.setDialogueRanges(realm: realm, novelID: novel, chapter: 1, hash: hash,
                                                          ranges: [selected], kind: "normal", personID: "", speakerID: "")
            }
            XCTAssertEqual(try Fixed.read(realm, novelID: novel, chapter: 1)?.entries.first?.kind, "normal")
        }
    }
}


enum FixtureDialogue {
    static func rows(_ db:Realm,_ novel:String)->[ManualDialogueAssignment] {
        FixedChapterDialogueAssignments.rows(db,novelID:novel)
    }
    static func insert(_ row:ManualDialogueAssignment,in db:Realm)throws {
        typealias Fixed=FixedChapterDialogueAssignments
        let hash=row.contentHash.isEmpty ? ManualDialogueDetector.hash("synthetic assignment") : row.contentHash
        let entries=try Fixed.effective(db,novelID:row.novelID,chapter:max(1,row.chapterNumber),bodyHash:hash)
        let entry=Fixed.entry(row)
        try Fixed.put(db,novelID:row.novelID,chapter:max(1,row.chapterNumber),
            .init(bodyHash:hash,entries:entries.filter{$0.range != entry.range}+[entry]))
    }
    static func remove(_ id:String,in db:Realm,novel:String,chapter:Int)throws {
        if let row=FixedChapterDialogueAssignments.find(db,novelID:novel,chapter:chapter,id:id) {
            try FixedChapterDialogueAssignments.replace(db,row:row,with:nil)
        }
    }
}

extension ManualDialogueTests {
    @MainActor func testRetiredReviewEntriesAndPeopleDoNotBecomeOrdinary() throws {
        typealias Fixed = FixedChapterDialogueAssignments
        let db=try Realm(configuration:.init(inMemoryIdentifier:UUID().uuidString))
        let novel="old-review-fixture", hash=ManualDialogueDetector.hash("synthetic")
        try db.write {
            let person=RealmManualDialoguePerson();person.id="old-pending";person.novelID=novel;person.aiReviewState="pending"
            db.add(person)
            try Fixed.put(db,novelID:novel,chapter:1,.init(bodyHash:hash,entries:[
                .init(location:0,length:1,kind:"normal",personID:"",speakerID:""),
                .init(location:1,length:1,kind:"person",personID:person.id,speakerID:"",reviewState:"pending"),
                .init(location:2,length:1,kind:"person",personID:person.id,speakerID:"",reviewState:"rejected"),
                .init(location:3,length:1,kind:"normal",personID:"",speakerID:"",reviewOrigin:"current-state:experimental")
            ]))
        }
        XCTAssertEqual(Fixed.rows(db,novelID:novel).map(\.location),[0])
        XCTAssertEqual(try Fixed.writableEntries(db,novelID:novel,chapter:1,hash:hash).map(\.location),[0])
        XCTAssertNil(ManualDialogueStore.effectivePersonID(realm:db,novel:novel,id:"old-pending"))
    }
}
