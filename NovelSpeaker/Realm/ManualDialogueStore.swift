import Foundation
import RealmSwift

/// An immutable settings revision. No Realm objects or thread-confined references escape preparation.
struct ManualDialogueSettings {
    struct Record {
        let id: String
        let page: Int
        let hash: String
        let range: NSRange
        let kind: String
        let personID: String
        let speakerID: String
        let updated: Date
    }
    let revision = UUID()
    let databaseQueryCount: Int
    let byPage: [Int:[Record]]
    let speakers: [String:SpeakerSetting]
    let personSpeakers: [String:String]
    init(byPage: [Int:[Record]], speakers: [String:SpeakerSetting], personSpeakers: [String:String], databaseQueryCount: Int = 0) {
        self.byPage = byPage; self.speakers = speakers; self.personSpeakers = personSpeakers
        self.databaseQueryCount = databaseQueryCount
    }
    static let empty = ManualDialogueSettings(byPage: [:], speakers: [:], personSpeakers: [:])

    static func load(realm: Realm, novelID: String, cache: StoryTextClassifier.SpeakerSettingCache) -> Self {
        let records = realm.objects(RealmManualDialogueAssignment.self).filter("isDeleted = false AND novelID = %@", novelID)
        guard !records.isEmpty else { return Self(byPage: [:], speakers: [:], personSpeakers: [:], databaseQueryCount: 1) }
        var pages: [Int:[Record]] = [:]
        for r in records {
            pages[r.chapterNumber, default: []].append(Record(id: r.id, page: r.chapterNumber,
                hash: r.contentHash, range: NSRange(location: r.location, length: r.length),
                kind: r.kind, personID: r.personID, speakerID: r.speakerID, updated: r.updatedDate))
        }
        var people: [String:String] = [:]
        let personIDs = Set(records.filter { $0.kind == "person" }.map { $0.personID })
        var queryCount = 1
        if !personIDs.isEmpty {
            queryCount += 1
            for p in realm.objects(RealmManualDialoguePerson.self).filter("isDeleted = false AND novelID = %@ AND id IN %@", novelID, Array(personIDs)) {
                people[p.id] = p.speakerID
            }
        }
        let ids = Set(records.filter { $0.kind == "speaker" }.map { $0.speakerID }).union(people.values).filter { !$0.isEmpty }
        var speakers: [String:SpeakerSetting] = [:]
        let lookupsBefore = cache.realmSpeakerLookupCount
        for id in ids {
            if let speaker = cache.speakerSetting(realm: realm, speakerID: id), speaker.type != "IRODORI" { speakers[id] = speaker }
        }
        return Self(byPage: pages, speakers: speakers, personSpeakers: people, databaseQueryCount: queryCount + cache.realmSpeakerLookupCount - lookupsBefore)
    }

    /// One exact hash per prepared page, only on pages which have saved assignments.
    func prepare(content: String, page: Int, sections: [SpeechSectionConfig], fallback: SpeakerSetting) -> ManualDialogueSnapshot? {
        guard let records = byPage[page], !records.isEmpty else { return nil }
        let hash = ManualDialogueDetector.hash(content)
        let matching = records.filter { $0.hash == hash }
        guard !matching.isEmpty else { return nil }
        // Translate all UTF-16 ranges using one page pass, rather than repeatedly walking
        // from the start for Range(NSRange, in: content) on each saved dialogue.
        let positions = ManualDialogueSnapshot.boundaryIndex(for: content)
        var spans: [ManualDialogueSpan] = []
        var seen = Set<NSRange>()
        for r in matching.sorted(by: { $0.updated == $1.updated ? $0.id > $1.id : $0.updated > $1.updated }) {
            guard r.range.location >= 0, r.range.length > 0, r.range.location <= Int.max - r.range.length,
                  seen.insert(r.range).inserted, let lower = positions[r.range.location],
                  let upper = positions[r.range.location + r.range.length] else { continue }
            let speaker: SpeakerSetting?
            switch r.kind {
            case "person": speaker = personSpeakers[r.personID].flatMap { speakers[$0] }
            case "speaker": speaker = speakers[r.speakerID]
            case "normal": speaker = sections.first(where: { content[lower..<upper].hasPrefix($0.startText) })?.speakerSetting ?? fallback
            default: speaker = nil
            }
            if let speaker { spans.append(ManualDialogueSpan(range: r.range, speaker: speaker)) }
        }
        guard !spans.isEmpty else { return nil }
        return ManualDialogueSnapshot(content: content, revision: revision, spans: spans, boundaryIndex: positions)
    }
}

enum ManualDialogueStore {
    static func removeNovel(realm: Realm, novelID: String) {
        for p in realm.objects(RealmManualDialoguePerson.self).filter("novelID = %@ AND isDeleted = false", novelID) { RealmUtil.Delete(realm: realm, model: p) }
        for a in realm.objects(RealmManualDialogueAssignment.self).filter("novelID = %@ AND isDeleted = false", novelID) { RealmUtil.Delete(realm: realm, model: a) }
    }

    /// Called in the same write transaction as a future speaker rename. Missing/deleted references
    /// are deliberately retained and shown as needing review; they never target another speaker.
    static func renameSpeakerReferences(realm: Realm, from: String, to: String) {
        for p in realm.objects(RealmManualDialoguePerson.self).filter("speakerID = %@", from) { p.speakerID = to; p.updatedDate = Date() }
        for a in realm.objects(RealmManualDialogueAssignment.self).filter("speakerID = %@", from) { a.speakerID = to; a.updatedDate = Date() }
    }

    static let personKeys = ["id", "novelID", "name", "speakerID", "isDeleted"]
    static let assignmentKeys = ["id", "novelID", "chapterNumber", "contentHash", "location", "length", "kind", "personID", "speakerID", "isDeleted"]

    static func export(realm: Realm, novelIDs: Set<String>? = nil) -> [String:Any] {
        func rows<T: Object>(_ objects: Results<T>, keys: [String]) -> [[String:Any]] {
            objects.filter { novelIDs?.contains($0.value(forKey: "novelID") as? String ?? "") ?? true }.map { obj in
                var row = obj.dictionaryWithValues(forKeys: keys)
                if let p = obj as? RealmManualDialoguePerson { row["updatedDate"] = NiftyUtility.Date2ISO8601String(date: p.updatedDate) }
                if let a = obj as? RealmManualDialogueAssignment { row["updatedDate"] = NiftyUtility.Date2ISO8601String(date: a.updatedDate) }
                return row
            }
        }
        return ["people": rows(realm.objects(RealmManualDialoguePerson.self), keys: personKeys),
                "assignments": rows(realm.objects(RealmManualDialogueAssignment.self), keys: assignmentKeys)]
    }

    static func restore(realm: Realm, data: [String:Any], speakerIDMap: [String:String] = [:]) {
        func date(_ row: [String:Any]) -> Date {
            (row["updatedDate"] as? String).flatMap { NiftyUtility.ISO8601String2Date(iso8601String: $0) } ?? Date(timeIntervalSince1970: 0)
        }
        // Merge IDs and preserve edits newer than the backup, including cloud tombstones.
        for row in data["people"] as? [[String:Any]] ?? [] {
            guard let id = row["id"] as? String, UUID(uuidString: id) != nil,
                  let novelID = row["novelID"] as? String, let name = row["name"] as? String,
                  let speaker = row["speakerID"] as? String else { continue }
            let updated = date(row)
            if let old = realm.object(ofType: RealmManualDialoguePerson.self, forPrimaryKey: id), old.updatedDate > updated { continue }
            let obj = RealmManualDialoguePerson(); obj.id = id; obj.novelID = novelID
            obj.name = name; obj.speakerID = speakerIDMap[speaker] ?? speaker
            obj.updatedDate = updated; obj.isDeleted = row["isDeleted"] as? Bool ?? false
            realm.add(obj, update: .modified)
        }
        for row in data["assignments"] as? [[String:Any]] ?? [] {
            guard let id = row["id"] as? String, UUID(uuidString: id) != nil,
                  let novelID = row["novelID"] as? String, let hash = row["contentHash"] as? String,
                  let page = row["chapterNumber"] as? Int, page > 0,
                  let person = row["personID"] as? String, let speaker = row["speakerID"] as? String,
                  let kind = row["kind"] as? String, ["normal", "person", "speaker"].contains(kind),
                  let location = row["location"] as? Int, location >= 0,
                  let length = row["length"] as? Int, length > 0, location <= Int.max - length else { continue }
            let updated = date(row)
            if let old = realm.object(ofType: RealmManualDialogueAssignment.self, forPrimaryKey: id), old.updatedDate > updated { continue }
            let obj = RealmManualDialogueAssignment(); obj.id = id; obj.novelID = novelID
            obj.chapterNumber = page; obj.contentHash = hash; obj.location = location; obj.length = length
            obj.kind = kind; obj.personID = person; obj.speakerID = speakerIDMap[speaker] ?? speaker
            obj.updatedDate = updated; obj.isDeleted = row["isDeleted"] as? Bool ?? false
            realm.add(obj, update: .modified)
        }
    }

    static func copy(from: Realm, to: Realm) throws {
        try to.write {
            for p in from.objects(RealmManualDialoguePerson.self) { to.add(RealmManualDialoguePerson(value: p), update: .modified) }
            for a in from.objects(RealmManualDialogueAssignment.self) { to.add(RealmManualDialogueAssignment(value: a), update: .modified) }
        }
    }
}

/// Owned by one generation run, never global. The caller issues a source revision whenever its
/// immutable story bulk changes. Keys do not compare/hash/scan the page on cache hits.
final class ManualDialoguePreparedPageCache {
    private struct Entry {
        let novelID: String
        let chapter: Int
        let settingsRevision: UUID
        let sourceRevision: UUID
        let prepared: StoryTextClassifier.PreparedStorySpeech
        let cost: Int
    }
    private let lock = NSLock()
    private var entries: [Entry] = []
    private let byteLimit: Int
    private(set) var preparationCount = 0
    var retainedBytes: Int { lock.lock(); defer { lock.unlock() }; return entries.reduce(0) { $0 + $1.cost } }
    init(byteLimit: Int = 2 * 1024 * 1024) { self.byteLimit = byteLimit }
    func removeAll() { lock.lock(); entries.removeAll(); lock.unlock() }
    func prepare(story: Story, settings: StoryTextClassifier.StorySpeechSettings, sourceRevision: UUID) -> StoryTextClassifier.PreparedStorySpeech {
        // No assignments: no hash, index, page retention, or cache bookkeeping.
        guard settings.manualDialogue.byPage[story.chapterNumber] != nil else {
            return StoryTextClassifier.PrepareStorySpeech(story: story, settings: settings)
        }
        lock.lock(); defer { lock.unlock() }
        if let i = entries.firstIndex(where: { $0.novelID == story.novelID && $0.chapter == story.chapterNumber && $0.settingsRevision == settings.revision && $0.sourceRevision == sourceRevision }) {
            let hit = entries.remove(at: i); entries.append(hit); return hit.prepared
        }
        preparationCount += 1
        let prepared = StoryTextClassifier.PrepareStorySpeech(story: story, settings: settings)
        // Conservative budget for retained page strings (UTF-16/native capacity) and interval metadata.
        let bytes = story.content.utf8.count
        let cost = bytes > Int.max / 4 ? Int.max : bytes * 4 + (prepared.manualSnapshot?.intervals.count ?? 0) * 128
        entries.removeAll { $0.novelID == story.novelID && $0.chapter == story.chapterNumber }
        if cost <= byteLimit {
            while !entries.isEmpty && (entries.count >= 2 || entries.reduce(0, { $0 + $1.cost }) > byteLimit - cost) { entries.removeFirst() }
            entries.append(Entry(novelID: story.novelID, chapter: story.chapterNumber, settingsRevision: settings.revision,
                sourceRevision: sourceRevision, prepared: prepared, cost: cost))
        }
        return prepared
    }
}
