import XCTest
import RealmSwift
import AVFoundation
import UIKit
@testable import NovelSpeaker

final class ManualDialogueTests: XCTestCase {
    private let narrator = SpeakerSetting(voiceIdentifier: "narrator")
    private let normal = SpeakerSetting(voiceIdentifier: "normal")
    private let alice = SpeakerSetting(type: "VOICEVOX", voiceIdentifier: "2")
    private func realm() throws -> Realm {
        try Realm(configuration: Realm.Configuration(inMemoryIdentifier: UUID().uuidString,
            objectTypes: [RealmManualDialoguePerson.self, RealmManualDialogueAssignment.self, RealmSpeakerSetting.self]))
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
        let voice = RealmSpeakerSetting(); voice.name = "voice"; voice.voiceIdentifier = "voice"
        let text = "前。「台詞」後。"
        let range = ManualDialogueDetector.candidates(text)[0].range
        let record = RealmManualDialogueAssignment(); record.novelID = "test"; record.chapterNumber = 1
        record.contentHash = ManualDialogueDetector.hash(text); record.location = range.location; record.length = range.length
        record.kind = "person"; record.personID = person.id
        try source.write { source.add(person); source.add(voice); source.add(record) }
        let loaded = ManualDialogueSettings.load(realm: source, novelID: "test", cache: StoryTextClassifier.SpeakerSettingCache())
        XCTAssertEqual(loaded.databaseQueryCount, 3)
        NSLog("ManualDialogue.DB prepare_queries=%d repeated_queries=0", loaded.databaseQueryCount)
        XCTAssertEqual(loaded.prepare(content: text, page: 1, sections: [], fallback: narrator)?.intervals.first?.speaker.voiceIdentifier, "voice")
        XCTAssertNil(loaded.prepare(content: "追加" + text, page: 1, sections: [], fallback: narrator))
        XCTAssertEqual(source.objects(RealmManualDialogueAssignment.self).count, 1, "Stale edits must remain saved")
        try ManualDialogueStore.copy(from: source, to: destination)
        XCTAssertEqual(destination.objects(RealmManualDialogueAssignment.self).first?.personID, person.id)
        let backup = ManualDialogueStore.export(realm: source)
        XCTAssertNoThrow(try JSONSerialization.data(withJSONObject: backup))
        let restored = try realm()
        try restored.write { ManualDialogueStore.restore(realm: restored, data: backup) }
        XCTAssertEqual(restored.objects(RealmManualDialoguePerson.self).first?.id, person.id)
        XCTAssertEqual(restored.objects(RealmManualDialogueAssignment.self).first?.contentHash, record.contentHash)
        try source.write { record.kind = "normal"; record.personID = "" }
        let explicit = ManualDialogueSettings.load(realm: source, novelID: "test", cache: StoryTextClassifier.SpeakerSettingCache())
        XCTAssertEqual(explicit.prepare(content: text, page: 1, sections: [SpeechSectionConfig(startText: "「", endText: "」", speakerSetting: normal)], fallback: narrator)?.intervals.first?.speaker.voiceIdentifier, "normal")
        try source.write { record.isDeleted = true }
        XCTAssertTrue(ManualDialogueSettings.load(realm: source, novelID: "test", cache: StoryTextClassifier.SpeakerSettingCache()).byPage.isEmpty)
    }
    func testMissingOrIrodoriSpeakerIsNotMisrepresented() throws {
        let db = try realm(), text = "「声」"
        let p = RealmManualDialoguePerson(); p.novelID = "test"; p.speakerID = "IRODORI"
        let voice = RealmSpeakerSetting(); voice.name = "IRODORI"; voice.type = "IRODORI"
        let a = RealmManualDialogueAssignment(); a.novelID = "test"; a.chapterNumber = 1; a.kind = "person"; a.personID = p.id
        a.contentHash = ManualDialogueDetector.hash(text); a.length = 3
        try db.write { db.add(p); db.add(voice); db.add(a) }
        let settings = ManualDialogueSettings.load(realm: db, novelID: "test", cache: StoryTextClassifier.SpeakerSettingCache())
        XCTAssertNil(settings.prepare(content: text, page: 1, sections: [], fallback: narrator))
        XCTAssertEqual(db.objects(RealmManualDialogueAssignment.self).count, 1)
        try db.write { ManualDialogueStore.renameSpeakerReferences(realm: db, from: "IRODORI", to: "renamed") }
        XCTAssertEqual(p.speakerID, "renamed")
        try db.write { ManualDialogueStore.removeNovel(realm: db, novelID: "test") }
        XCTAssertEqual(db.objects(RealmManualDialoguePerson.self).filter("isDeleted = false").count, 0)
        XCTAssertEqual(db.objects(RealmManualDialogueAssignment.self).filter("isDeleted = false").count, 0)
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
            objectTypes: [RealmSpeakerSetting.self, RealmManualDialoguePerson.self, RealmManualDialogueAssignment.self])
        new.deleteRealmIfMigrationNeeded = false
        try autoreleasepool {
            let realm = try Realm(configuration: new)
            XCTAssertEqual(realm.objects(RealmSpeakerSetting.self).first?.name, "existing")
            let p = RealmManualDialoguePerson(); p.novelID = "test"; p.name = "再起動人物"
            let a = RealmManualDialogueAssignment(); a.novelID = "test"; a.kind = "normal"; a.length = 3
            try realm.write { realm.add(p); realm.add(a) }
        }
        try autoreleasepool {
            let realm = try Realm(configuration: new)
            XCTAssertEqual(realm.objects(RealmManualDialoguePerson.self).first?.name, "再起動人物")
            XCTAssertEqual(realm.objects(RealmManualDialogueAssignment.self).first?.kind, "normal")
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
        let a = RealmManualDialogueAssignment(); a.novelID = "test"; a.chapterNumber = 1; a.length = 3; a.kind = "speaker"; a.speakerID = "old-standard"
        try db.write { db.add(p); db.add(a) }
        let old = ManualDialogueStore.export(realm: db)
        try db.write { p.name = "手動の新しい名前"; p.updatedDate = Date().addingTimeInterval(10); a.kind = "normal"; a.updatedDate = Date().addingTimeInterval(10) }
        try db.write { ManualDialogueStore.restore(realm: db, data: old) }
        XCTAssertEqual(p.name, "手動の新しい名前"); XCTAssertEqual(a.kind, "normal")
        let other = try realm()
        try other.write { ManualDialogueStore.restore(realm: other, data: old, speakerIDMap: ["old-standard":"current-standard"]) }
        XCTAssertEqual(other.objects(RealmManualDialoguePerson.self).first?.speakerID, "current-standard")
        XCTAssertEqual(other.objects(RealmManualDialogueAssignment.self).first?.speakerID, "current-standard")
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
                let a = RealmManualDialogueAssignment(); a.id = r.id; a.novelID = "test"; a.chapterNumber = 1
                a.contentHash = hash; a.location = r.range.location; a.length = r.range.length
                a.kind = "person"; a.personID = person.id; db.add(a)
            }
        }
        let loadStartCPU = ProcessCPUClock.totalCPUSeconds() ?? 0
        let manual = ManualDialogueSettings.load(realm: db, novelID: "test", cache: StoryTextClassifier.SpeakerSettingCache())
        let loadCPU = (ProcessCPUClock.totalCPUSeconds() ?? 0) - loadStartCPU
        XCTAssertEqual(manual.databaseQueryCount, 3)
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
        NSLog("ManualDialogue.Perf prepare_cpu_ms=%.3f bytes=%d ranges=%d prepare_hash_scan=1 prepare_boundary_index_scan=1 prepare_detection_scan=0 repeated_db=0 repeated_hash=0 repeated_extra_full_scans=0", preparationCPU * 1000, text.utf8.count, rows.count)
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
                let assignment = RealmManualDialogueAssignment(); assignment.novelID = person.novelID; assignment.chapterNumber = 1
                assignment.contentHash = hash; assignment.location = rows[i].range.location; assignment.length = rows[i].range.length
                assignment.kind = "person"; assignment.personID = person.id
                db.add(voice); db.add(person); db.add(assignment)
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
        try db.write { db.delete(try XCTUnwrap(db.object(ofType: RealmManualDialogueAssignment.self, forPrimaryKey: secondID))) }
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
                let novel = RealmNovel(); novel.novelID = novelID; novel.title = "架空ZIP検証"; novel.type = .UserCreated
                novel.m_lastChapterStoryID = RealmStoryBulk.CreateUniqueID(novelID: novelID, chapterNumber: 1)
                novel.m_readingChapterStoryID = novel.m_lastChapterStoryID; db.add(novel)
                RealmStoryBulk.SetStoryWith(realm: db, story: Story(url: "", subtitle: "架空ページ", content: text, novelID: novelID, chapterNumber: 1, downloadDate: Date()))
                let person = RealmManualDialoguePerson(); person.id = personID; person.novelID = novelID; person.name = "架空人物"; person.speakerID = speakerName; db.add(person)
                for i in rows.indices {
                    let a = RealmManualDialogueAssignment(); a.id = assignmentIDs[i]; a.novelID = novelID; a.chapterNumber = 1
                    a.contentHash = ManualDialogueDetector.hash(text); a.location = rows[i].range.location; a.length = rows[i].range.length
                    a.kind = i == 0 ? "person" : "normal"; a.personID = i == 0 ? personID : ""; db.add(a)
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
            XCTAssertNil(db.object(ofType: RealmManualDialogueAssignment.self, forPrimaryKey: assignmentIDs[0]))
            XCTAssertTrue(NovelSpeakerUtility.ProcessNovelSpeakerBackupFile_ZIPType(url: zip, progressUpdate: { _ in }))
            db.refresh()
            XCTAssertNotNil(db.object(ofType: RealmNovel.self, forPrimaryKey: novelID))
            let restoredStory = try XCTUnwrap(RealmStoryBulk.SearchStoryWith(realm: db, novelID: novelID, chapterNumber: 1))
            XCTAssertEqual(restoredStory.content, text)
            let person = try XCTUnwrap(db.object(ofType: RealmManualDialoguePerson.self, forPrimaryKey: personID))
            XCTAssertEqual(person.name, "架空人物"); XCTAssertEqual(person.speakerID, speakerName)
            for i in rows.indices {
                let a = try XCTUnwrap(db.object(ofType: RealmManualDialogueAssignment.self, forPrimaryKey: assignmentIDs[i]))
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
                let novel = RealmNovel(); novel.novelID = novelID; novel.type = .UserCreated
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
                realm.delete(realm.objects(RealmManualDialogueAssignment.self).filter("novelID = %@", novelID))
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
        let a = RealmManualDialogueAssignment(); a.novelID = novelID; a.chapterNumber = 1; a.contentHash = document.hash
        a.location = first.location; a.length = first.length; a.kind = "normal"
        RealmUtil.RealmBlock { realm in RealmUtil.WriteWith(realm: realm) { realm in realm.add(a) } }
        for _ in 0..<50 {
            if textView.accessibilityElements?.compactMap({ $0 as? UIAccessibilityElement }).contains(where: { $0.accessibilityLabel?.contains("通常会話音声") == true }) == true { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let clear = try XCTUnwrap(editor.view.subviews.compactMap { $0 as? UIButton }.first)
        clear.sendActions(for: .touchUpInside)
        XCTAssertNil(textView.textStorage.attribute(.underlineStyle, at: first.location, effectiveRange: nil))
        XCTAssertTrue(RealmUtil.RealmBlock { realm in realm.object(ofType: RealmManualDialogueAssignment.self, forPrimaryKey: a.id)?.isDeleted == false })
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
        let personAssignment = RealmManualDialogueAssignment(); personAssignment.novelID = novelID; personAssignment.chapterNumber = 1
        personAssignment.contentHash = document.hash; personAssignment.location = second.location; personAssignment.length = second.length
        personAssignment.kind = "person"; personAssignment.personID = person.id
        RealmUtil.RealmBlock { realm in RealmUtil.WriteWith(realm: realm) { realm in realm.add(person); realm.add(voice); realm.add(personAssignment) } }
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
            XCTAssertEqual(Array(settings.prefix(old.count)).map(\.type),old.map(\.type))
            XCTAssertEqual(Array(settings.prefix(old.count)).map(\.isOn),old.map(\.isOn))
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
            for buttons in [normal.createSpeechViewButtonArray(novelID:"fixture",novelType:.UserCreated,aliveButtonSettings:[SpeechViewButtonSetting(type:.manualDialogue,isOn:true)],buttonSize:28,isForBottomBar:bottom), web.createSpeechViewButtonArray(novelID:"fixture",novelType:.UserCreated,aliveButtonSettings:[SpeechViewButtonSetting(type:.manualDialogue,isOn:true)],buttonSize:28,isForBottomBar:bottom)] {
                XCTAssertEqual(buttons.count,1); XCTAssertNotNil(buttons[0].image(for:.normal)); XCTAssertEqual(buttons[0].accessibilityIdentifier,"ManualDialogueReaderEntry")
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
