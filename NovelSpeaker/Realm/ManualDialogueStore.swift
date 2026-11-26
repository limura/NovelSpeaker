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
    let rule: DialogueDetectionRule
    let databaseQueryCount: Int
    let byPage: [Int:[Record]]
    let speakers: [String:SpeakerSetting]
    let personSpeakers: [String:String]
    init(byPage: [Int:[Record]], speakers: [String:SpeakerSetting], personSpeakers: [String:String], databaseQueryCount: Int = 0, rule: DialogueDetectionRule = .japanese) {
        self.rule = rule
        self.byPage = byPage; self.speakers = speakers; self.personSpeakers = personSpeakers
        self.databaseQueryCount = databaseQueryCount
    }
    static let empty = ManualDialogueSettings(byPage: [:], speakers: [:], personSpeakers: [:])

    static func load(realm: Realm, novelID: String, cache: StoryTextClassifier.SpeakerSettingCache, page:Int?=nil, includeAssignment: ((ManualDialogueAssignment) -> Bool)? = nil) -> Self {
        let rule = DialogueRuleStore.effective(realm: realm, novelID: novelID)
        let scoped = FixedChapterDialogueAssignments.rows(realm,novelID:novelID,chapter:page)
        if let includeAssignment {
            return loadRecords(scoped.filter(includeAssignment), realm: realm, novelID: novelID, cache: cache, rule: rule)
        }
        return loadRecords(scoped.filter{ManualDialogueStore.includesAssignment($0,realm:realm)},
                           realm:realm,novelID:novelID,cache:cache,rule:rule)
    }

    private static func loadRecords<Rows: Collection>(_ records: Rows, realm: Realm, novelID: String,
        cache: StoryTextClassifier.SpeakerSettingCache, rule: DialogueDetectionRule) -> Self where Rows.Element == ManualDialogueAssignment {
        guard !records.isEmpty else { return Self(byPage: [:], speakers: [:], personSpeakers: [:], databaseQueryCount: 2, rule: rule) }
        var pages: [Int:[Record]] = [:]
        for r in records {
            guard let personID = r.kind == "person" ? ManualDialogueStore.effectivePersonID(realm:realm,novel:novelID,id:r.personID) : r.personID else{continue}
            pages[r.chapterNumber, default: []].append(Record(id: r.id, page: r.chapterNumber,
                hash: r.contentHash, range: NSRange(location: r.location, length: r.length),
                kind: r.kind, personID: personID, speakerID: r.speakerID, updated: r.updatedDate))
        }
        var people: [String:String] = [:]
        let personIDs = Set(pages.values.joined().filter { $0.kind == "person" }.map { $0.personID })
        var queryCount = 2
        if !personIDs.isEmpty {
            queryCount += 1
            for p in realm.objects(RealmManualDialoguePerson.self).filter("isDeleted = false AND novelID = %@ AND id IN %@ AND aiReviewState != %@", novelID, Array(personIDs), "rejected") {
                people[p.id] = p.speakerID
            }
        }
        let ids = Set(records.filter { $0.kind == "speaker" }.map { $0.speakerID }).union(people.values).filter { !$0.isEmpty }
        var speakers: [String:SpeakerSetting] = [:]
        let lookupsBefore = cache.realmSpeakerLookupCount
        for id in ids {
            if let speaker = cache.speakerSetting(realm: realm, speakerID: id), (speaker.type != "IRODORI" || UUID(uuidString: speaker.voiceIdentifier) != nil) { speakers[id] = speaker }
        }
        return Self(byPage: pages, speakers: speakers, personSpeakers: people, databaseQueryCount: queryCount + cache.realmSpeakerLookupCount - lookupsBefore, rule: rule)
    }

    /// One exact hash per prepared page, only on pages which have saved assignments.
    func prepare(content: String, page: Int, sections: [SpeechSectionConfig], fallback: SpeakerSetting) -> ManualDialogueSnapshot? {
        guard let records = byPage[page], !records.isEmpty else { return nil }
        let hash = ManualDialogueDetector.hash(content)
        let activeRanges = Set(ManualDialogueDetector.candidates(content, rule: rule).map(\.range))
        let matching = records.filter { $0.page == page && $0.hash == hash && activeRanges.contains($0.range) }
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


/// Exact spelling only: no case folding, fuzzy matching or automatic person merging.
enum CharacterAliasError: Error, LocalizedError {
    case invalid, ambiguous(String), stale
    var errorDescription: String? {
        switch self {
        case .invalid: return NSLocalizedString("IrodoriL10n_Check_character_names_and_aliases_Names_must_be_1_100_characters_wit", value: "Check character names and aliases. Names must be 1–100 characters, with up to 100 aliases (one per line). Invalid alias data was not overwritten.", comment: "Irodori and AI interface")
        case .ambiguous(let name): return String(format: NSLocalizedString("IrodoriL10n_is_also_another_character_s_name_or_alias_Stopped_without_merging_ch", value: "“%@” is also another character's name or alias. Stopped without merging characters. Review it in character and voice editing.", comment: "Irodori and AI interface"), String(describing: name))
        case .stale: return NSLocalizedString("IrodoriL10n_This_character_was_changed_or_deleted_Reopen_this_screen", value: "This character was changed or deleted. Reopen this screen.", comment: "Irodori and AI interface")
        }
    }
}
enum CharacterAliases {
    static func name(_ value: String) throws -> String {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.count <= 100, value.utf8.count <= 1024, !value.contains("\n"), !value.contains("\r") else { throw CharacterAliasError.invalid }
        return value
    }
    static func normalized(_ values: [String], canonical: String) throws -> [String] {
        guard values.count <= 100 else { throw CharacterAliasError.invalid }
        var seen = Set<String>(), result: [String] = []
        for raw in values {
            let value = try name(raw)
            if value != canonical, seen.insert(value).inserted { result.append(value) }
        }
        return result
    }
    static func decode(_ json: String, canonical: String) throws -> [String] {
        guard json.utf8.count <= 32768, let data = json.data(using: .utf8),
              let values = try? JSONDecoder().decode([String].self, from: data) else { throw CharacterAliasError.invalid }
        return try normalized(values, canonical: canonical)
    }
    static func encode(_ values: [String], canonical: String) throws -> String {
        let data = try JSONEncoder().encode(normalized(values, canonical: canonical))
        guard data.count <= 32768 else { throw CharacterAliasError.invalid }
        return String(decoding: data, as: UTF8.self)
    }
    static func checkAmbiguity(_ aliases: [String], personID: String, novelID: String, realm: Realm) throws {
        for other in realm.objects(RealmManualDialoguePerson.self).filter("novelID = %@ AND isDeleted = false", novelID) where other.id != personID {
            let names = Set(other.aliases).union([other.name])
            if let conflict = aliases.first(where: { names.contains($0) }) { throw CharacterAliasError.ambiguous(conflict) }
        }
    }
    static func update(realm: Realm, id: String, expectedName: String, expectedAliases: [String], name rawName: String, aliases: [String]) throws {
        guard realm.isInWriteTransaction, let person = realm.object(ofType: RealmManualDialoguePerson.self, forPrimaryKey: id), !person.isDeleted,
              person.name == expectedName, Array(person.aliases) == expectedAliases else { throw CharacterAliasError.stale }
        let name = try self.name(rawName), values = try normalized(aliases, canonical: name)
        // Existing ambiguous spellings can be retained; newly introduced aliases must be reviewed.
        let old = Set(person.aliases)
        try checkAmbiguity((name == person.name ? [] : [name]) + values.filter { !old.contains($0) }, personID: id, novelID: person.novelID, realm: realm)
        _ = try encode(values, canonical: name) // Keep the existing wire-size ceiling.
        person.name = name; person.replaceAliases(values); person.updatedDate = Date()
        ManualDialogueAIReview.confirmPerson(person)
    }
}

/// Source of truth for the fixed-key chapter value. Do not mirror the
/// legacy UUID records: a remote winner represents the complete chapter.
struct ManualDialogueAssignment: Equatable {
    var id=UUID().uuidString
    var novelID=""
    var chapterNumber=0
    var contentHash=""
    var location=0,length=0
    var kind="",personID="",speakerID=""
    var updatedDate=Date()
    var aiReviewState="",aiReviewOrigin=""
}

enum FixedChapterDialogueAssignments {
    enum Failure: LocalizedError {
        case invalidValue, staleBody, wrongTransaction, capacityExceeded

        var errorDescription: String? {
            guard case .capacityExceeded = self else { return nil }
            return NSLocalizedString("Dialogue_ChapterCapacityExceeded",
                                     value: "This page reached the dialogue assignment storage limit. Existing assignments were kept.",
                                     comment: "A chapter snapshot exceeded its entry or byte limit")
        }
    }
    struct Entry: Codable, Equatable {
        let location:Int,length:Int
        let kind:String,personID:String,speakerID:String
        var writeID:String? = nil
        var updated:Date? = nil
        var reviewState:String? = nil
        var reviewOrigin:String? = nil
        var range:NSRange {NSRange(location:location,length:length)}
        var valid:Bool {
            guard location>=0,length>0,location<=Int.max-length,
                  personID.utf8.count<=1024,speakerID.utf8.count<=1024,
                  (writeID?.utf8.count ?? 0)<=128,(reviewOrigin?.utf8.count ?? 0)<=256,
                  ["","pending","rejected"].contains(reviewState ?? ""),
                  updated?.timeIntervalSinceReferenceDate.isFinite != false else{return false}
            switch kind {
            case "normal","clear":return personID.isEmpty && speakerID.isEmpty
            case "person":return !personID.isEmpty && speakerID.isEmpty
            case "speaker":return personID.isEmpty && !speakerID.isEmpty
            default:return false
            }
        }
    }
    struct Value:Codable,Equatable {
        let version:Int
        let bodyHash:String
        let entries:[Entry]
        init(bodyHash:String,entries:[Entry]) {
            self.version=1;self.bodyHash=bodyHash
            self.entries=entries.sorted{$0.location == $1.location ? $0.length<$1.length : $0.location<$1.location}
        }
        var valid:Bool {
            version==1 && bodyHash.utf8.count==64 &&
                bodyHash.utf8.allSatisfy{(48...57).contains($0) || (97...102).contains($0)} &&
                entries.count<=maxEntries && entries.allSatisfy(\.valid) &&
                entries==Value(bodyHash:bodyHash,entries:entries).entries &&
                Set(entries.map(\.range)).count==entries.count
        }
    }
    private static let maxEntries=3000
    private static let maxPayload=524_288
    static func key(novelID:String,chapter:Int)->String {
        "dialogue-chapter-v1-"+AIAnalysisSnapshot.digest(String(novelID.utf8.count)+":"+novelID+":"+String(chapter))
    }
    private static func row(_ realm:Realm,novelID:String,chapter:Int)->RealmManualDialogueChapterAssignments? {
        realm.object(ofType:RealmManualDialogueChapterAssignments.self,forPrimaryKey:key(novelID:novelID,chapter:chapter))
    }
    static func read(_ realm:Realm,novelID:String,chapter:Int)throws->Value? {
        guard let stored=row(realm,novelID:novelID,chapter:chapter),!stored.isDeleted else{return nil}
        guard stored.novelID==novelID,stored.chapterNumber==chapter,!stored.payload.isEmpty,
              stored.payload.count<=maxPayload,
              let value=try? JSONDecoder().decode(Value.self,from:stored.payload),value.valid else{throw Failure.invalidValue}
        return value
    }
    static func effective(_ realm:Realm,novelID:String,chapter:Int,bodyHash:String)throws->[Entry] {
        guard let value=try read(realm,novelID:novelID,chapter:chapter),value.bodyHash==bodyHash else{return []}
        return value.entries.filter(isOrdinary)
    }
    static func put(_ realm:Realm,novelID:String,chapter:Int,_ value:Value)throws {
        guard realm.isInWriteTransaction else{throw Failure.wrongTransaction}
        guard value.entries.count <= maxEntries else { throw Failure.capacityExceeded }
        guard chapter>0,!novelID.isEmpty,value.valid else{throw Failure.invalidValue}
        let e=JSONEncoder();e.outputFormatting=[.sortedKeys]
        let payload=try e.encode(value)
        guard payload.count <= maxPayload else { throw Failure.capacityExceeded }
        let r=RealmManualDialogueChapterAssignments();r.novelID=novelID;r.chapterNumber=chapter
        r.id=key(novelID:novelID,chapter:chapter);r.payload=payload
        realm.add(r,update:.modified)
    }
    static func edit(_ realm:Realm,novelID:String,chapter:Int,expectedBodyHash:String,
                     ranges:[NSRange],kind:String?,personID:String="",speakerID:String="",entryIDs:[NSRange:String]=[:])throws {
        guard realm.isInWriteTransaction else{throw Failure.wrongTransaction}
        guard let body=DialogueRuleStore.persistedStory(realm:realm,novelID:novelID,chapter:chapter),
              ManualDialogueDetector.hash(body.content)==expectedBodyHash else{throw Failure.staleBody}
        let rule=DialogueRuleStore.effective(realm:realm,novelID:novelID)
        let valid=Set(ManualDialogueDetector.candidates(body.content,rule:rule).map(\.range))
        let selected=Set(ranges)
        guard !selected.isEmpty,selected.isSubset(of:valid) else{throw Failure.invalidValue}
        let prior=try writableEntries(realm,novelID:novelID,chapter:chapter,hash:expectedBodyHash)
        var entries=prior.filter{!selected.contains($0.range)}
        let timestamp=Date()
        entries += selected.map{range in
            if let kind {return Entry(location:range.location,length:range.length,kind:kind,personID:personID,speakerID:speakerID,
                writeID:entryIDs[range] ?? UUID().uuidString,updated:timestamp)}
            return Entry(location:range.location,length:range.length,kind:"clear",personID:"",speakerID:"")
        }
        try put(realm,novelID:novelID,chapter:chapter,Value(bodyHash:expectedBodyHash,entries:entries))
        ManualDialogueAIReview.pruneDisplacedPeople(realm,novelID:novelID,
            entries:prior.filter{selected.contains($0.range)})
    }
    static func available(_ realm:Realm)->Bool {
        realm.schema.objectSchema.contains{$0.className==RealmManualDialogueChapterAssignments.className()}
    }
    static func entry(_ row:ManualDialogueAssignment)->Entry {
        .init(location:row.location,length:row.length,kind:row.kind,personID:row.personID,speakerID:row.speakerID,
              writeID:row.id,updated:row.updatedDate,reviewState:row.aiReviewState.isEmpty ? nil:row.aiReviewState,
              reviewOrigin:row.aiReviewOrigin.isEmpty ? nil:row.aiReviewOrigin)
    }
    private static func projection(_ entry:Entry,id:String,novelID:String,chapter:Int,hash:String)->ManualDialogueAssignment {
        var row=ManualDialogueAssignment()
        row.id=entry.writeID ?? id+":"+String(entry.location)+":"+String(entry.length)
        row.novelID=novelID;row.chapterNumber=chapter;row.contentHash=hash
        row.location=entry.location;row.length=entry.length;row.kind=entry.kind;row.personID=entry.personID
        row.speakerID=entry.speakerID;row.updatedDate=entry.updated ?? Date(timeIntervalSince1970:0)
        row.aiReviewState=entry.reviewState ?? "";row.aiReviewOrigin=entry.reviewOrigin ?? ""
        return row
    }
    static func isOrdinary(_ entry:Entry)->Bool {
        (entry.reviewState ?? "").isEmpty && !(entry.reviewOrigin ?? "").hasPrefix("current-state:")
    }
    /// The format already describes ordinary and experimental states; keep ordinary bytes unchanged when possible.
    static func withoutRetiredReview(_ data:Data)->Data? {
        guard data.count<=maxPayload,
              let value=try? JSONDecoder().decode(Value.self,from:data),value.valid else{return nil}
        let ordinary=value.entries.filter(isOrdinary)
        guard ordinary.count != value.entries.count else{return nil}
        let encoder=JSONEncoder();encoder.outputFormatting=[.sortedKeys]
        guard let clean=try? encoder.encode(Value(bodyHash:value.bodyHash,entries:ordinary)),
              clean.count<=maxPayload else{return nil}
        return clean
    }
    static func rows(_ realm:Realm,novelID:String,chapter:Int?=nil)->[ManualDialogueAssignment] {
        guard available(realm) else{return []}
        let fixed=realm.objects(RealmManualDialogueChapterAssignments.self).filter("novelID == %@",novelID)
        let scope=chapter.map{fixed.filter("chapterNumber == %@",$0)} ?? fixed
        return scope.flatMap { stored -> [ManualDialogueAssignment] in
            guard let value=try? read(realm,novelID:novelID,chapter:stored.chapterNumber) else{return []}
            return value.entries.filter{$0.kind != "clear" && isOrdinary($0)}.map{
                projection($0,id:stored.id,novelID:novelID,chapter:stored.chapterNumber,hash:value.bodyHash)
            }
        }
    }
    static func writableEntries(_ realm:Realm,novelID:String,chapter:Int,hash:String)throws->[Entry] {
        try effective(realm,novelID:novelID,chapter:chapter,bodyHash:hash)
    }
    static func append(_ realm:Realm,_ entries:[ManualDialogueAssignment])throws {
        for group in Dictionary(grouping:entries,by:{key(novelID:$0.novelID,chapter:$0.chapterNumber)}).values {
            guard let first=group.first else{continue}
            let n=first.novelID,c=first.chapterNumber,h=first.contentHash
            guard let body=DialogueRuleStore.persistedStory(realm:realm,novelID:n,chapter:c),
                  ManualDialogueDetector.hash(body.content)==h,group.allSatisfy({$0.contentHash==h}) else{throw Failure.staleBody}
            let new=group.map(entry),ranges=Set(new.map(\.range))
            let existing=try writableEntries(realm,novelID:n,chapter:c,hash:h)
            guard !existing.contains(where:{ranges.contains($0.range) && $0.reviewState != "rejected"}) else{throw Failure.invalidValue}
            try put(realm,novelID:n,chapter:c,.init(bodyHash:h,entries:existing.filter{!ranges.contains($0.range)}+new))
        }
    }
    static func replace(_ realm:Realm,row expected:ManualDialogueAssignment,with replacement:Entry?)throws {
        let n=expected.novelID,c=expected.chapterNumber,h=expected.contentHash
        guard available(realm), let value=try read(realm,novelID:n,chapter:c),
              value.bodyHash==h else {throw Failure.staleBody}
        let entries=value.entries
        guard let selected=entries.first(where:{$0.range==NSRange(location:expected.location,length:expected.length)}),
              projection(selected,id:key(novelID:n,chapter:c),novelID:n,chapter:c,hash:h)==expected
        else{throw Failure.invalidValue}
        try put(realm,novelID:n,chapter:c,.init(bodyHash:h,entries:entries.filter{$0.range != selected.range}+(replacement.map{[$0]} ?? [])))
    }
    static func removeNovel(_ realm:Realm,novelID:String) {
        guard available(realm) else{return}
        for row in Array(realm.objects(RealmManualDialogueChapterAssignments.self).filter("novelID == %@",novelID)) {
            RealmUtil.Delete(realm:realm,model:row)
        }
    }
    static func find(_ realm:Realm,novelID:String,chapter:Int,id:String)->ManualDialogueAssignment? {
        rows(realm,novelID:novelID,chapter:chapter).first{$0.id==id}
    }
    /// Intended for the normal authored editor's write boundary (not raw
    /// StoryBulk import or restore). The body store and the optional reset
    /// join the caller's transaction.
    static func saveLocallyEditedStory(_ realm:Realm,story:Story)throws {
        guard realm.isInWriteTransaction else{throw Failure.wrongTransaction}
        let prior=DialogueRuleStore.persistedStory(realm:realm,novelID:story.novelID,chapter:story.chapterNumber)
        // Validate any stored value before the existing StoryBulk path
        // touches its file; a malformed snapshot must not lead to half a save.
        if available(realm),prior?.content != story.content {
            _ = try read(realm,novelID:story.novelID,chapter:story.chapterNumber)
        }
        RealmStoryBulk.SetStoryWith(realm:realm,story:story)
        if let prior,prior.content != story.content {
            let oldHash=ManualDialogueDetector.hash(prior.content),newHash=ManualDialogueDetector.hash(story.content)
            ManualDialoguePeopleCompletion.replaceBody(realm,novelID:story.novelID,chapter:story.chapterNumber,oldHash:oldHash)
            if available(realm) {try localBodyChanged(realm,novelID:story.novelID,chapter:story.chapterNumber,oldHash:oldHash,newHash:newHash)}
            guard DialogueRuleStore.persistedStory(realm:realm,novelID:story.novelID,chapter:story.chapterNumber)?.content==story.content
            else{throw Failure.staleBody}
        }
    }
    /// Called only by a trusted local body-edit transaction, not IceCream
    /// inbound. Skip a missing snapshot or an already-received replacement.
    static func localBodyChanged(_ realm:Realm,novelID:String,chapter:Int,oldHash:String,newHash:String)throws {
        guard realm.isInWriteTransaction else{throw Failure.wrongTransaction}
        guard oldHash != newHash,let existing=try read(realm,novelID:novelID,chapter:chapter),
              existing.bodyHash==oldHash else{return}
        guard let body=DialogueRuleStore.persistedStory(realm:realm,novelID:novelID,chapter:chapter),
              ManualDialogueDetector.hash(body.content)==newHash else{throw Failure.staleBody}
        try put(realm,novelID:novelID,chapter:chapter,Value(bodyHash:newHash,entries:[]))
    }
}

/// Review is metadata on effective assignments/persons, not a parallel set
/// of drafts or an operation history. Unmarked data is never eligible.
enum ManualDialoguePeopleCompletion {
    private static func available(_ realm:Realm)->Bool {
        realm.schema.objectSchema.contains{$0.className==RealmManualDialoguePeopleCompletion.className()}
    }
    private static func marker(_ realm:Realm,novelID:String,chapter:Int)->RealmManualDialoguePeopleCompletion? {
        guard available(realm) else{return nil}
        return realm.object(ofType:RealmManualDialoguePeopleCompletion.self,forPrimaryKey:FixedChapterDialogueAssignments.key(novelID:novelID,chapter:chapter))
    }
    private static func stamp(hash:String,rule:String)->String {hash+"|"+rule}
    static func matches(_ realm:Realm,novelID:String,chapter:Int,hash:String,rule:String)->Bool {
        guard let row=marker(realm,novelID:novelID,chapter:chapter),!row.isDeleted else{return false}
        return row.novelID==novelID && row.chapter==chapter && row.stamp==stamp(hash:hash,rule:rule)
    }
    static func matches(_ stamps:[Int:String],chapter:Int,hash:String,rule:String)->Bool {
        stamps[chapter]==stamp(hash:hash,rule:rule)
    }
    static func mark(_ realm:Realm,novelID:String,chapter:Int,hash:String,rule:String) {
        guard available(realm),realm.isInWriteTransaction else{return}
        let row=RealmManualDialoguePeopleCompletion()
        row.id=FixedChapterDialogueAssignments.key(novelID:novelID,chapter:chapter)
        row.novelID=novelID;row.chapter=chapter;row.stamp=stamp(hash:hash,rule:rule)
        realm.add(row,update:.modified)
    }
    static func scoped(_ realm:Realm,novelID:String,range:ClosedRange<Int>,rule:String)->[Int:String] {
        guard available(realm) else{return [:]}
        var stamps:[Int:String]=[:]
        let rows=realm.objects(RealmManualDialoguePeopleCompletion.self)
            .filter("novelID == %@ AND chapter >= %@ AND chapter <= %@ AND isDeleted == false",novelID,range.lowerBound,range.upperBound)
        for row in rows where row.id==FixedChapterDialogueAssignments.key(novelID:novelID,chapter:row.chapter) && row.stamp.hasSuffix("|"+rule) {
            stamps[row.chapter]=row.stamp
        }
        return stamps
    }
    static func remove(_ realm:Realm,novelID:String,from chapter:Int?=nil) {
        guard available(realm),realm.isInWriteTransaction else{return}
        let rows=realm.objects(RealmManualDialoguePeopleCompletion.self).filter("novelID == %@ AND isDeleted == false",novelID)
        for row in Array(chapter.map{rows.filter("chapter >= %@",$0)} ?? rows) {RealmUtil.Delete(realm:realm,model:row)}
    }
    static func replaceBody(_ realm:Realm,novelID:String,chapter:Int,oldHash:String) {
        guard realm.isInWriteTransaction,let row=marker(realm,novelID:novelID,chapter:chapter),
              !row.isDeleted,row.stamp.hasPrefix(oldHash+"|") else{return}
        RealmUtil.Delete(realm:realm,model:row)
    }
    private struct BackupRow {
        let novelID:String,chapter:Int,stamp:String
        var hash:String {String(stamp.prefix(64))}
        var rule:String {String(stamp.dropFirst(65))}
        var key:String {FixedChapterDialogueAssignments.key(novelID:novelID,chapter:chapter)}
    }
    private static let maxBackupMarkers=200_000
    private static let maxBackupMarkerBytes=32*1024*1024
    private static func checked(_ novel:String,_ page:Int,_ stamp:String)->BackupRow? {
        let parts=stamp.split(separator:"|",omittingEmptySubsequences:false)
        guard (1...8192).contains(novel.utf8.count),(1..<Int.max).contains(page),
              parts.count==2,parts[0].utf8.count==64,
              parts[0].utf8.allSatisfy({(48...57).contains($0)||(97...102).contains($0)}),
              DialogueDetectionRule(rawValue:String(parts[1])) != nil
        else{return nil}
        return .init(novelID:novel,chapter:page,stamp:stamp)
    }
    static func exportBackup(_ realm:Realm,novelIDs:Set<String>?)throws->[[String:Any]] {
        guard available(realm) else{return []}
        var result:[[String:Any]]=[],bytes=0
        let rows=realm.objects(RealmManualDialoguePeopleCompletion.self).filter("isDeleted == false").sorted(byKeyPath:"id")
        for row in rows where novelIDs?.contains(row.novelID) ?? true {
            guard let value=checked(row.novelID,row.chapter,row.stamp),value.key==row.id else{continue}
            bytes+=value.novelID.utf8.count+value.stamp.utf8.count+64
            guard result.count<maxBackupMarkers,bytes<=maxBackupMarkerBytes else{throw ManualDialogueStore.BackupGuardFailure.managed}
            result.append(["novelID":value.novelID,"chapterNumber":value.chapter,"stamp":value.stamp])
        }
        return result
    }
    private static func backupRows(_ raw:Any?)throws->[BackupRow] {
        guard let raw else{return []}
        guard let rows=raw as? [[String:Any]],rows.count<=maxBackupMarkers else{throw ManualDialogueStore.BackupGuardFailure.managed}
        var seen=Set<String>(),bytes=0
        return try rows.map {
            guard let novel=$0["novelID"] as? String,
                  let page=$0["chapterNumber"] as? Int,
                  let stamp=$0["stamp"] as? String,stamp.utf8.count<=100,
                  let value=checked(novel,page,stamp),seen.insert(value.key).inserted
            else{throw ManualDialogueStore.BackupGuardFailure.managed}
            bytes+=novel.utf8.count+stamp.utf8.count+64
            guard bytes<=maxBackupMarkerBytes else{throw ManualDialogueStore.BackupGuardFailure.managed}
            return value
        }
    }
    static func validateBackup(_ raw:Any?)throws { _=try backupRows(raw) }
    static func restoreBackup(_ realm:Realm,raw:Any?)throws {
        let rows=try backupRows(raw)
        guard !rows.isEmpty else{return}
        guard available(realm),realm.isInWriteTransaction else{throw ManualDialogueStore.BackupGuardFailure.managed}
        for (novelID,group) in Dictionary(grouping:rows,by:{ $0.novelID }) {
            guard let novel=RealmNovel.SearchNovelWith(realm:realm,novelID:novelID),!novel.isDeleted else{continue}
            let rule=DialogueRuleStore.effective(realm:realm,novelID:novelID).rawValue
            let last=novel.lastChapterNumber
            var bulkNumber:Int?,bodies:[Int:String]=[:]
            for row in group.sorted(by:{$0.chapter<$1.chapter}) where row.rule==rule {
                guard (last.map{row.chapter<=$0} ?? true),marker(realm,novelID:novelID,chapter:row.chapter)==nil else{continue}
                let number=RealmStoryBulk.CalcBulkChapterNumber(chapterNumber:row.chapter)
                if number != bulkNumber {
                    bodies.removeAll(keepingCapacity:true)
                    if let bulk=RealmStoryBulk.SearchStoryBulkWith(realm:realm,novelID:novelID,chapterNumber:row.chapter),
                       let bytes=bulk.LoadCreamAssetBinary(),let stories=RealmStoryBulk.StoryZipedAssetToStoryArray(zipedData:bytes) {
                        for story in stories where story.novelID==novelID && bodies[story.chapterNumber]==nil {
                            bodies[story.chapterNumber]=story.content
                        }
                    }
                    bulkNumber=number
                }
                // Lightweight restore may not contain downloaded chapter text. Such
                // a marker remains inert until the exact body is present. An already
                // occupied but different chapter is not eligible at all.
                guard bodies[row.chapter].map({ManualDialogueDetector.hash($0)==row.hash}) ?? (novel.type != .UserCreated) else{continue}
                mark(realm,novelID:novelID,chapter:row.chapter,hash:row.hash,rule:rule)
            }
        }
    }
    static func copy(from:Realm,to:Realm)throws {
        guard available(from) else{return}
        let rows=from.objects(RealmManualDialoguePeopleCompletion.self)
        guard !rows.isEmpty else{return}
        guard available(to) else{throw ManualDialogueStore.BackupGuardFailure.managed}
        for row in rows {to.add(RealmManualDialoguePeopleCompletion(value:row),update:.modified)}
    }
}

enum ManualDialogueAIReview {
    typealias Fixed = FixedChapterDialogueAssignments
    private static let pending = "unconfirmed-ai-v1"
    private static let deferred = "rejected-ai-v1"
    static var assignmentOrigin: String { pending }
    static func isUnconfirmed(_ origin: String) -> Bool {
        origin == pending || origin.hasPrefix(pending + ":")
    }

    private struct Birth: Equatable {
        let chapter: Int
        let hash: String
        let fingerprint: String
        let wasRejected: Bool
        var encoded: String {
            "\(wasRejected ? ManualDialogueAIReview.deferred : ManualDialogueAIReview.pending):\(chapter):\(hash):\(fingerprint)"
        }
        init?(origin: String) {
            let parts=origin.split(separator:":",omittingEmptySubsequences:false)
            guard parts.count==4, [Self.pendingPrefix, Self.deferredPrefix].contains(String(parts[0])),
                  let chapter=Int(parts[1]),chapter>0,
                  [parts[2],parts[3]].allSatisfy({v in
                      v.utf8.count==64 && v.utf8.allSatisfy{(48...57).contains($0) || (97...102).contains($0)}
                  }) else{return nil}
            self.init(chapter:chapter,hash:String(parts[2]),fingerprint:String(parts[3]),wasRejected:parts[0]==Self.deferredPrefix)
        }
        init(chapter:Int,hash:String,fingerprint:String,wasRejected:Bool=false) {
            self.chapter=chapter;self.hash=hash;self.fingerprint=fingerprint;self.wasRejected=wasRejected
        }
        private static var pendingPrefix: String { ManualDialogueAIReview.pending }
        private static var deferredPrefix: String { ManualDialogueAIReview.deferred }
        var rejected: Birth { .init(chapter:chapter,hash:hash,fingerprint:fingerprint,wasRejected:true) }
    }
    private static func fingerprint(_ person: RealmManualDialoguePerson) -> String {
        // Verify the person's user-visible content, including changes received
        // from a build that did not know to clear the origin on a manual edit.
        let fields=[person.name,person.speakerID,person.avatarStyleJSON]+Array(person.aliases)
        let framed=fields.map{"\($0.utf8.count):\($0)"}.joined()
        return AIAnalysisSnapshot.digest(framed)
    }
    static func markPerson(_ person: RealmManualDialoguePerson, chapter: Int, hash: String) {
        person.aiReviewOrigin=Birth(chapter:chapter,hash:hash,fingerprint:fingerprint(person)).encoded
    }
    static func confirmPerson(_ person: RealmManualDialoguePerson) {
        guard Birth(origin:person.aiReviewOrigin) != nil else {return}
        person.aiReviewOrigin=""
        person.updatedDate=Date()
    }
    static func checkedPersonOrigin(_ raw: String, person: RealmManualDialoguePerson) -> String {
        guard let birth=Birth(origin:raw),birth.fingerprint==fingerprint(person) else{return ""}
        return birth.encoded
    }

    static func updatePersonOriginAfterPortraitRestore(_ person:RealmManualDialoguePerson,checkedOrigin:String) {
        guard let birth=Birth(origin:checkedOrigin) else{return}
        person.aiReviewOrigin=Birth(chapter:birth.chapter,hash:birth.hash,fingerprint:fingerprint(person),wasRejected:birth.wasRejected).encoded
    }

    fileprivate struct Change: Equatable {
        let chapter:Int
        let value:Fixed.Value
        let targeted:Set<NSRange>
    }
    fileprivate struct PersonChange: Equatable {
        let id:String
        let origin:String
        let retainOnReject:Bool
        let wasRejected:Bool
        let chapter:Int
    }
    struct Preview: Equatable {
        let novelID:String
        let chapters:ClosedRange<Int>
        fileprivate let changes:[Change]
        fileprivate let people:[PersonChange]
        var assignmentCount:Int { changes.reduce(0){$0+$1.targeted.count} }
        var personCount:Int { people.filter{!$0.wasRejected}.count }
        var retainedPersonCount:Int { people.filter{!$0.wasRejected && $0.retainOnReject}.count }
        var pendingChapters:[Int] {
            Set(changes.map(\.chapter)+people.filter{!$0.wasRejected}.map(\.chapter)).sorted()
        }
        var isEmpty:Bool { assignmentCount==0 && personCount==0 }
    }

    /// Earlier rejected people kept alive by another page can be removed
    /// after a manual replacement/clear removes their last reference too.
    static func pruneDisplacedPeople(_ realm:Realm,novelID:String,entries:[Fixed.Entry]) {
        var candidates=Set(entries.lazy.filter{$0.kind=="person"}.map(\.personID)).filter{id in
            guard let person=realm.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:id),
                  !person.isDeleted,person.novelID==novelID,let birth=Birth(origin:person.aiReviewOrigin),
                  birth.wasRejected,birth.fingerprint==fingerprint(person) else{return false}
            return true
        }
        guard !candidates.isEmpty else{return}
        let stored=realm.objects(RealmManualDialogueChapterAssignments.self).filter("novelID = %@ AND isDeleted = false",novelID)
        for row in stored {
            // Corrupt/unreadable data is not proof a person is unreferenced.
            guard let value=try? Fixed.read(realm,novelID:novelID,chapter:row.chapterNumber) else{return}
            candidates.subtract(value.entries.lazy.filter{$0.kind=="person" && Fixed.isOrdinary($0)}.map(\.personID))
            if candidates.isEmpty{return}
        }
        for id in candidates {
            if let person=realm.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:id) {
                RealmUtil.Delete(realm:realm,model:person)
            }
        }
    }

    /// Reuse the editor's decoded assignment rows; a label refresh must not
    /// construct a full review or read body text for pages without AI results.
    static func hasPending(realm:Realm,novelID:String,people:Results<RealmManualDialoguePerson>,
                           assignments:[ManualDialogueAssignment])->Bool {
        guard let last=RealmNovel.SearchNovelWith(realm:realm,novelID:novelID)?.lastChapterNumber,
              last>0 else{return false}
        var checked:[Int:String]=[:]
        func current(_ chapter:Int,_ hash:String)->Bool {
            guard (1...last).contains(chapter) else{return false}
            if let prior=checked[chapter] {return prior==hash}
            let actual=DialogueRuleStore.persistedStory(realm:realm,novelID:novelID,chapter:chapter)
                .map{ManualDialogueDetector.hash($0.content)} ?? ""
            checked[chapter]=actual
            return actual==hash
        }
        if assignments.contains(where:{row in
            isPendingAssignment(kind:row.kind,origin:row.aiReviewOrigin) && current(row.chapterNumber,row.contentHash)
        }) {return true}
        return people.contains{person in
            guard let birth=validBirth(of:person),!birth.wasRejected else{return false}
            return current(birth.chapter,birth.hash)
        }
    }
    private static func validBirth(of person:RealmManualDialoguePerson)->Birth? {
        guard let birth=Birth(origin:person.aiReviewOrigin),birth.fingerprint==fingerprint(person) else{return nil}
        return birth
    }
    private static func isPendingAssignment(kind:String,origin:String?)->Bool {
        kind=="person" && origin==pending
    }

    static func preview(realm: Realm, novelID: String, chapters: ClosedRange<Int>) throws -> Preview {
        guard chapters.lowerBound>0,
              let novel=RealmNovel.SearchNovelWith(realm:realm,novelID:novelID),
              !novel.isDeleted,let last=novel.lastChapterNumber,chapters.upperBound<=last else{throw AIAnalysisError.stale}
        var hashes:[Int:String]=[:]
        func hash(_ chapter:Int)->String? {
            if let prior=hashes[chapter] {return prior}
            guard let story=DialogueRuleStore.persistedStory(realm:realm,novelID:novelID,chapter:chapter) else{return nil}
            let hash=ManualDialogueDetector.hash(story.content);hashes[chapter]=hash
            return hash
        }
        var people:[(RealmManualDialoguePerson,Birth)]=[]
        for person in realm.objects(RealmManualDialoguePerson.self)
            .filter("novelID = %@ AND isDeleted = false AND aiReviewState = ''",novelID).sorted(byKeyPath:"id") {
            guard let birth=validBirth(of:person),
                  birth.wasRejected || chapters.contains(birth.chapter) && hash(birth.chapter)==birth.hash else{continue}
            people.append((person,birth))
        }
        let personIDs=Set(people.map{$0.0.id})
        var changes:[Change]=[],surviving=Set<String>(),affected=Set<String>()
        let all=realm.objects(RealmManualDialogueChapterAssignments.self).filter("novelID = %@ AND isDeleted = false",novelID)
        let scope=personIDs.isEmpty ? all.filter("chapterNumber >= %@ AND chapterNumber <= %@",chapters.lowerBound,chapters.upperBound) : all
        for row in scope.sorted(byKeyPath:"chapterNumber") {
            guard let value=try Fixed.read(realm,novelID:novelID,chapter:row.chapterNumber) else{continue}
            let couldReview=chapters.contains(row.chapterNumber) && value.entries.contains{
                isPendingAssignment(kind:$0.kind,origin:$0.reviewOrigin) && Fixed.isOrdinary($0)
            }
            let current=couldReview && hash(row.chapterNumber)==value.bodyHash
            var targeted=Set<NSRange>()
            for entry in value.entries where entry.kind=="person" && Fixed.isOrdinary(entry) {
                if current,isPendingAssignment(kind:entry.kind,origin:entry.reviewOrigin) {
                    targeted.insert(entry.range);affected.insert(entry.personID)
                } else if personIDs.contains(entry.personID) {surviving.insert(entry.personID)}
            }
            if !targeted.isEmpty {changes.append(.init(chapter:row.chapterNumber,value:value,targeted:targeted))}
        }
        let reviewPeople=people.compactMap{person,birth -> PersonChange? in
            let hasReferences=surviving.contains(person.id)
            // Only finish an earlier requested rejection when this action
            // removes one of that person's references. Unrelated pages leave
            // the deferred decision alone.
            guard !birth.wasRejected || affected.contains(person.id) && !hasReferences else{return nil}
            return .init(id:person.id,origin:birth.encoded,retainOnReject:hasReferences,wasRejected:birth.wasRejected,chapter:birth.chapter)
        }
        return .init(novelID:novelID,chapters:chapters,changes:changes,people:reviewPeople)
    }

    static func resolve(realm: Realm, expected: Preview, accept: Bool) throws {
        guard realm.isInWriteTransaction,!expected.isEmpty,
              try preview(realm:realm,novelID:expected.novelID,chapters:expected.chapters)==expected
        else{throw AIAnalysisError.stale}
        var confirmedPersonIDs=Set<String>()
        for page in expected.changes {
            let entries=page.value.entries.compactMap{ entry -> Fixed.Entry? in
                guard page.targeted.contains(entry.range) else{return entry}
                guard accept else{return nil} // Unlike a manual clear, allow fresh inference.
                var confirmed=entry;confirmed.reviewOrigin=nil;confirmedPersonIDs.insert(entry.personID)
                return confirmed
            }
            try Fixed.put(realm,novelID:expected.novelID,chapter:page.chapter,
                          .init(bodyHash:page.value.bodyHash,entries:entries))
        }
        for item in expected.people where !accept || !item.wasRejected {
            guard let person=realm.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:item.id),
                  !person.isDeleted,let birth=Birth(origin:item.origin) else{throw AIAnalysisError.stale}
            if accept {
                confirmPerson(person)
            } else if item.retainOnReject {
                person.aiReviewOrigin=birth.rejected.encoded
            } else {
                RealmUtil.Delete(realm:realm,model:person)
            }
        }
        // Accepting a line also adopts its character, even when that
        // character was detected on a different page.
        for id in confirmedPersonIDs {
            if let person=realm.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:id),
               !person.isDeleted,person.novelID==expected.novelID {confirmPerson(person)}
        }
    }
}

enum ManualDialogueStore {
    static func effectivePersonID(realm:Realm,novel:String,id:String)->String? {
        guard let person=realm.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:id) else{return id}
        return person.novelID==novel && !person.isDeleted && person.aiReviewState.isEmpty ? id : nil
    }

    static func includesAssignment(_ row:ManualDialogueAssignment,realm:Realm)->Bool {
        row.aiReviewState.isEmpty && !row.aiReviewOrigin.hasPrefix("current-state:")
    }

    static func setDialogueRanges(realm: Realm, novelID: String, chapter: Int, hash: String, ranges: [NSRange],
                                  kind: String, personID: String, speakerID: String) throws {
        try FixedChapterDialogueAssignments.edit(realm,novelID:novelID,chapter:chapter,expectedBodyHash:hash,
            ranges:ranges,kind:kind,personID:personID,speakerID:speakerID)
        if kind=="person",let person=realm.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:personID),
           !person.isDeleted,person.novelID==novelID {ManualDialogueAIReview.confirmPerson(person)}
    }

    static func clearDialogueRanges(realm:Realm,novelID:String,chapter:Int,hash:String,ranges:[NSRange])throws {
        try FixedChapterDialogueAssignments.edit(realm,novelID:novelID,chapter:chapter,expectedBodyHash:hash,ranges:ranges,kind:nil)
    }

    /// Called around the local author's explicit chapter deletion only.
    /// Capture persisted hashes for sparse existing assignment/receipt pages.
    static func trackedHashesBeforeLocalDeletion(_ realm:Realm,novelID:String,from first:Int)->[Int:String] {
        var pages=Set<Int>()
        if FixedChapterDialogueAssignments.available(realm) {
            pages.formUnion(realm.objects(RealmManualDialogueChapterAssignments.self)
                .filter("novelID==%@ AND chapterNumber >= %@",novelID,first).map(\.chapterNumber))
        }
        return Dictionary(uniqueKeysWithValues:pages.compactMap{ page in
            DialogueRuleStore.persistedStory(realm:realm,novelID:novelID,chapter:page)
                .map{(page,ManualDialogueDetector.hash($0.content))}
        })
    }
    static func finishLocalDeletion(_ realm:Realm,novelID:String,deleted:Int,prior:[Int:String]) {
        guard realm.isInWriteTransaction else{return}
        let last=RealmNovel.SearchNovelWith(realm:realm,novelID:novelID)?.lastChapterNumber ?? 0
        for (page,oldHash) in prior {
            let actual=DialogueRuleStore.persistedStory(realm:realm,novelID:novelID,chapter:page)
                .map{ManualDialogueDetector.hash($0.content)}
            guard page==deleted || actual.map({$0 != oldHash})==true || (actual==nil && page>last) else{continue}
            if FixedChapterDialogueAssignments.available(realm),
               let old=try? FixedChapterDialogueAssignments.read(realm,novelID:novelID,chapter:page),old.bodyHash==oldHash {
                if let actual {
                    try? FixedChapterDialogueAssignments.put(realm,novelID:novelID,chapter:page,.init(bodyHash:actual,entries:[]))
                } else if page>last,let row=realm.object(ofType:RealmManualDialogueChapterAssignments.self,
                    forPrimaryKey:FixedChapterDialogueAssignments.key(novelID:novelID,chapter:page)) {
                    RealmUtil.Delete(realm:realm,model:row)
                }
            }
        }
    }
    static func removeNovel(realm: Realm, novelID: String) {
        if realm.schema.objectSchema.contains(where:{$0.className==RealmManualDialogueDirectCursor.className()}),
           let cursor=realm.object(ofType:RealmManualDialogueDirectCursor.self,forPrimaryKey:novelID) {realm.delete(cursor)}
        if realm.schema.objectSchema.contains(where:{$0.className==RealmManualDialogueAliasReview.className()}),
           let review=realm.object(ofType:RealmManualDialogueAliasReview.self,forPrimaryKey:novelID) {realm.delete(review)}
        ManualDialoguePeopleCompletion.remove(realm,novelID:novelID)
        FixedChapterDialogueAssignments.removeNovel(realm,novelID:novelID)
        for p in realm.objects(RealmManualDialoguePerson.self).filter("novelID = %@ AND isDeleted = false", novelID) { RealmUtil.Delete(realm: realm, model: p) }
    }

    /// Called in the same write transaction as a future speaker rename. Missing/deleted references
    /// are deliberately retained and shown as needing review; they never target another speaker.
    static func renameSpeakerReferences(realm: Realm, from: String, to: String) {
        for p in realm.objects(RealmManualDialoguePerson.self).filter("speakerID = %@", from) { p.speakerID = to; p.updatedDate = Date() }
        if from != to, FixedChapterDialogueAssignments.available(realm) {
            for row in realm.objects(RealmManualDialogueChapterAssignments.self).filter("isDeleted == false") {
                guard let value=try? FixedChapterDialogueAssignments.read(realm,novelID:row.novelID,chapter:row.chapterNumber),
                      value.entries.contains(where:{$0.kind=="speaker" && $0.speakerID==from}) else{continue}
                let entries=value.entries.map { entry in
                    guard entry.kind=="speaker",entry.speakerID==from else{return entry}
                    return FixedChapterDialogueAssignments.Entry(location:entry.location,length:entry.length,kind:entry.kind,
                        personID:entry.personID,speakerID:to,writeID:entry.writeID,updated:Date(),
                        reviewState:entry.reviewState,reviewOrigin:entry.reviewOrigin)
                }
                try? FixedChapterDialogueAssignments.put(realm,novelID:row.novelID,chapter:row.chapterNumber,.init(bodyHash:value.bodyHash,entries:entries))
            }
        }
    }

    static let personKeys = ["id", "novelID", "name", "avatarStyleJSON", "speakerID", "aiReviewOrigin", "isDeleted"]

    enum BackupGuardFailure: LocalizedError {
        case managed
        var errorDescription: String? {
            NSLocalizedString("ManualDialogue_ManagedBackupUnsupported",
                value: "This operation cannot preserve the dialogue review state for a managed book. Nothing was copied or restored.",
                comment: "Blocked legacy backup, restore or copy of a managed book")
        }
    }

    static func requireLegacyTransferSafe(_ realm:Realm,novelIDs:Set<String>?=nil)throws {
        guard FixedChapterDialogueAssignments.available(realm) else{return}
        for row in realm.objects(RealmManualDialogueChapterAssignments.self) where !row.isDeleted && (novelIDs?.contains(row.novelID) ?? true) {
            guard try FixedChapterDialogueAssignments.read(realm,novelID:row.novelID,chapter:row.chapterNumber) != nil else{throw BackupGuardFailure.managed}
        }
    }
    static func requireLegacyDialogueRestoreSafe(_ realm:Realm,data:[String:Any])throws {
        try ManualDialoguePeopleCompletion.validateBackup(data["peopleCompletion"])
        let novels=Set(["people","chapterAssignments","assignments","peopleCompletion"].flatMap{(data[$0] as? [[String:Any]] ?? []).compactMap{$0["novelID"] as? String}})
        try requireLegacyTransferSafe(realm,novelIDs:novels)
    }

    static func export(realm: Realm, novelIDs: Set<String>? = nil, includePeopleCompletion:Bool=true) throws -> [String:Any] {
        func rows<T: Object>(_ objects: Results<T>, keys: [String]) -> [[String:Any]] {
            objects.filter { novelIDs?.contains($0.value(forKey: "novelID") as? String ?? "") ?? true }.map { obj in
                var row = obj.dictionaryWithValues(forKeys: keys)
                if let p = obj as? RealmManualDialoguePerson { row["updatedDate"] = NiftyUtility.Date2ISO8601String(date: p.updatedDate); row["aliasesJSON"] = p.aliasesJSON }
                return row
            }
        }
        var chapters:[[String:Any]]=[]
        if FixedChapterDialogueAssignments.available(realm) {
            for row in realm.objects(RealmManualDialogueChapterAssignments.self) where novelIDs?.contains(row.novelID) ?? true {
                if row.isDeleted {continue}
                guard let value=try FixedChapterDialogueAssignments.read(realm,novelID:row.novelID,chapter:row.chapterNumber)
                else{throw BackupGuardFailure.managed}
                // As before, normal archives carry committed assignments only.
                let entries=value.entries.filter(FixedChapterDialogueAssignments.isOrdinary)
                let data=try JSONEncoder().encode(FixedChapterDialogueAssignments.Value(bodyHash:value.bodyHash,entries:entries))
                chapters.append(["novelID":row.novelID,"chapterNumber":row.chapterNumber,"payload":data.base64EncodedString()])
            }
        }
        var output:[String:Any] = ["people":rows(realm.objects(RealmManualDialoguePerson.self).filter("aiReviewState = ''"),keys:personKeys),
                                   "chapterAssignments":chapters]
        if includePeopleCompletion {output["peopleCompletion"]=try ManualDialoguePeopleCompletion.exportBackup(realm,novelIDs:novelIDs)}
        return output
    }

    static func restore(realm: Realm, data: [String:Any], speakerIDMap: [String:String] = [:], restoredCropIDs:[UUID:UUID]=[:]) throws {
        func remapPortrait(_ person:RealmManualDialoguePerson,from sourceID:UUID,to targetID:UUID)throws {
            guard var style=ManualDialogueAvatarStyle.decode(person.avatarStyleJSON),style.userImageID==sourceID else{return}
            let origin=ManualDialogueAIReview.checkedPersonOrigin(person.aiReviewOrigin,person:person)
            style.userImageID=targetID
            person.avatarStyleJSON=String(decoding:try JSONEncoder().encode(style),as:UTF8.self)
            ManualDialogueAIReview.updatePersonOriginAfterPortraitRestore(person,checkedOrigin:origin)
        }
        func date(_ row: [String:Any]) -> Date {
            (row["updatedDate"] as? String).flatMap { NiftyUtility.ISO8601String2Date(iso8601String: $0) } ?? Date(timeIntervalSince1970: 0)
        }
        typealias Fixed=FixedChapterDialogueAssignments
        try ManualDialoguePeopleCompletion.validateBackup(data["peopleCompletion"])
        var fixedPages:[(String,Int,Fixed.Value)]=[]
        if let chapters=data["chapterAssignments"] as? [[String:Any]], !chapters.isEmpty {
            guard Fixed.available(realm) else{throw BackupGuardFailure.managed}
            var seen=Set<String>()
            for row in chapters {
                guard let novel=row["novelID"] as? String,!novel.isEmpty,let chapter=row["chapterNumber"] as? Int,chapter>0,
                      let encoded=row["payload"] as? String,encoded.utf8.count<=700_000,
                      let data=Data(base64Encoded:encoded),data.count<=524_288,
                      let value=try? JSONDecoder().decode(Fixed.Value.self,from:data),value.valid,
                      seen.insert(Fixed.key(novelID:novel,chapter:chapter)).inserted
                else{throw BackupGuardFailure.managed}
                let entries=value.entries.filter(Fixed.isOrdinary).map{ entry -> Fixed.Entry in
                    .init(location:entry.location,length:entry.length,kind:entry.kind,personID:entry.personID,
                        speakerID:entry.kind=="speaker" ? speakerIDMap[entry.speakerID] ?? entry.speakerID : entry.speakerID,
                        writeID:entry.writeID,updated:entry.updated,reviewState:entry.reviewState,reviewOrigin:entry.reviewOrigin)
                }
                let mapped=Fixed.Value(bodyHash:value.bodyHash,entries:entries)
                guard mapped.valid,(try JSONEncoder().encode(mapped)).count<=524_288 else{throw BackupGuardFailure.managed}
                fixedPages.append((novel,chapter,mapped))
            }
        }
        for (novel,chapter,value) in fixedPages {
            // No backup may revive a chapter with a current explicit clear.
            if realm.object(ofType:RealmManualDialogueChapterAssignments.self,forPrimaryKey:Fixed.key(novelID:novel,chapter:chapter))==nil {
                try Fixed.put(realm,novelID:novel,chapter:chapter,value)
            }
        }
        // Merge legacy IDs and preserve edits newer than the backup, including cloud tombstones.
        for row in data["people"] as? [[String:Any]] ?? [] {
            guard let id = row["id"] as? String, UUID(uuidString: id) != nil,
                  let novelID = row["novelID"] as? String, let name = row["name"] as? String,
                  let speaker = row["speakerID"] as? String, (row["aiReviewState"] as? String ?? "").isEmpty else { continue }
            let updated = date(row)
            let archiveStyle=(row["avatarStyleJSON"] as? String).flatMap(ManualDialogueAvatarStyle.decode)
            let old=realm.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:id)
            if let old,let original=archiveStyle?.userImageID,let replacement=restoredCropIDs[original] {
                // Existing people are not rewound to the archived snapshot.
                // Relink only the exact original asset still referenced by
                // the same live person, retaining newer names/voices/styles.
                guard !old.isDeleted,row["isDeleted"] as? Bool != true,old.novelID==novelID,
                      ManualDialogueAvatarStyle.decode(old.avatarStyleJSON)?.userImageID==original
                else{continue}
                try remapPortrait(old,from:original,to:replacement)
                old.updatedDate=Date()
                continue
            }
            if let old,old.updatedDate>updated {continue}
            let aliases: [String]
            if let raw = row["aliasesJSON"] {
                guard let json = raw as? String, let values = try? CharacterAliases.decode(json, canonical: name) else { continue }
                aliases = values
            } else {
                let prior = realm.object(ofType: RealmManualDialoguePerson.self, forPrimaryKey: id)
                guard let values = try? CharacterAliases.normalized(prior.map {Array($0.aliases)} ?? [],canonical:name) else { continue }
                aliases = values
            }
            let obj = RealmManualDialoguePerson(); obj.id = id; obj.novelID = novelID
            let oldAvatar = realm.object(ofType: RealmManualDialoguePerson.self, forPrimaryKey: id)?.avatarStyleJSON ?? ""
            obj.avatarStyleJSON = (row["avatarStyleJSON"] as? String).flatMap { $0.utf8.count <= 1024 ? $0 : nil } ?? oldAvatar
            obj.name = name; obj.replaceAliases(aliases); obj.speakerID = speakerIDMap[speaker] ?? speaker
            obj.aiReviewOrigin=ManualDialogueAIReview.checkedPersonOrigin(row["aiReviewOrigin"] as? String ?? "",person:obj)
            if let original=archiveStyle?.userImageID,let replacement=restoredCropIDs[original] {
                try remapPortrait(obj,from:original,to:replacement)
            }
            obj.updatedDate = updated; obj.isDeleted = row["isDeleted"] as? Bool ?? false
            realm.add(obj, update: .modified)
        }
        struct LegacyPage:Hashable {let novel:String;let chapter:Int;let hash:String}
        var legacy:[LegacyPage:[Fixed.Entry]]=[:]
        for row in data["assignments"] as? [[String:Any]] ?? [] {
            guard let id=row["id"] as? String,UUID(uuidString:id) != nil,row["isDeleted"] as? Bool != true,
                  let novel=row["novelID"] as? String,!novel.isEmpty,let chapter=row["chapterNumber"] as? Int,chapter>0,
                  let hash=row["contentHash"] as? String,let location=row["location"] as? Int,
                  let length=row["length"] as? Int,let kind=row["kind"] as? String,["normal","person","speaker"].contains(kind),
                  let person=row["personID"] as? String,let speaker=row["speakerID"] as? String else{continue}
            let entry=Fixed.Entry(location:location,length:length,kind:kind,personID:person,speakerID:kind=="speaker" ? speakerIDMap[speaker] ?? speaker:speaker,writeID:id,updated:date(row))
            guard entry.valid else{continue}
            legacy[.init(novel:novel,chapter:chapter,hash:hash),default:[]].append(entry)
        }
        for (page,entries) in legacy {
            guard realm.object(ofType:RealmManualDialogueChapterAssignments.self,forPrimaryKey:Fixed.key(novelID:page.novel,chapter:page.chapter))==nil,
                  let story=DialogueRuleStore.persistedStory(realm:realm,novelID:page.novel,chapter:page.chapter),
                  ManualDialogueDetector.hash(story.content)==page.hash else{continue}
            let detected=Set(ManualDialogueDetector.candidates(story.content,rule:DialogueRuleStore.effective(realm:realm,novelID:page.novel)).map(\.range))
            var seen=Set<NSRange>()
            let current=entries.sorted{($0.updated ?? .distantPast,$0.writeID ?? "") > ($1.updated ?? .distantPast,$1.writeID ?? "")}
                .filter{detected.contains($0.range) && seen.insert($0.range).inserted}
            guard !current.isEmpty else{continue}
            try Fixed.put(realm,novelID:page.novel,chapter:page.chapter,.init(bodyHash:page.hash,entries:current))
        }
        try ManualDialoguePeopleCompletion.restoreBackup(realm,raw:data["peopleCompletion"])
    }

    static func requireNoLocalAIReviewBeforeCopy(_ from:Realm)throws {
        // Realm mode conversion deletes its source database after success.
        // Never silently discard a local review, including empty results.
        let models=Set(from.schema.objectSchema.map(\.className))
        func has<T:Object>(_ type:T.Type)->Bool{models.contains(type.className())}
        // Narrow legacy/transfer Realm configurations deliberately omit
        // unrelated tables; never query a type outside that configuration.
        guard (!has(RealmManualDialogueChapterAssignments.self) || from.objects(RealmManualDialogueChapterAssignments.self).allSatisfy({ row in
                  if row.isDeleted {return true}
                  guard let value=try? FixedChapterDialogueAssignments.read(from,novelID:row.novelID,chapter:row.chapterNumber) else{return false}
                  return value.valid
              })) else {
            throw AIAnalysisError.stale
        }
    }

    static func copy(from: Realm, to: Realm) throws {
        try requireNoLocalAIReviewBeforeCopy(from)
        try to.write {
            // This is the same-device Realm mode conversion, not a backup or
            // SyncObject path. Carry the local retry proof with canonical data.
            let cursorClass=RealmManualDialogueDirectCursor.className()
            if from.schema.objectSchema.contains(where:{$0.className==cursorClass}) {
                let progress=from.objects(RealmManualDialogueDirectCursor.self)
                if !progress.isEmpty {
                    guard to.schema.objectSchema.contains(where:{$0.className==cursorClass}) else{throw BackupGuardFailure.managed}
                    for row in progress {to.add(RealmManualDialogueDirectCursor(value:row),update:.modified)}
                }
            }
            for p in from.objects(RealmManualDialoguePerson.self) { to.add(RealmManualDialoguePerson(value: p), update: .modified) }
            try ManualDialoguePeopleCompletion.copy(from:from,to:to)
            if FixedChapterDialogueAssignments.available(from),FixedChapterDialogueAssignments.available(to) {
                for row in from.objects(RealmManualDialogueChapterAssignments.self) {
                    to.add(RealmManualDialogueChapterAssignments(value:row),update:.modified)
                }
            } else if FixedChapterDialogueAssignments.available(from),!from.objects(RealmManualDialogueChapterAssignments.self).isEmpty {
                throw BackupGuardFailure.managed
            }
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

/// Realm publishes status confirmations as modifications even though the
/// synthesized text and effective voice have not changed.
enum ManualDialoguePlaybackObservation {
    fileprivate struct Slot:Hashable {let chapter:Int,hash:String,location:Int,length:Int}
    fileprivate struct Assignment:Equatable {let kind:String,personID:String,speakerID:String}
    struct Inputs:Equatable {
        fileprivate let assignments:[Slot:Assignment]
        fileprivate let voices:[String:String]
    }
    static func inputs(realm:Realm,novelID:String)->Inputs {
        let active=FixedChapterDialogueAssignments.rows(realm,novelID:novelID)
            .filter{ManualDialogueStore.includesAssignment($0,realm:realm)}
            .sorted{$0.updatedDate==$1.updatedDate ? $0.id>$1.id : $0.updatedDate>$1.updatedDate}
        var slots:[Slot:Assignment]=[:]
        for row in active {
            let slot=Slot(chapter:row.chapterNumber,hash:row.contentHash,location:row.location,length:row.length)
            guard let personID=row.kind=="person" ? ManualDialogueStore.effectivePersonID(realm:realm,novel:novelID,id:row.personID) : row.personID else{continue}
            if slots[slot]==nil {slots[slot] = .init(kind:row.kind,personID:personID,speakerID:row.speakerID)}
        }
        let people=Set(slots.values.filter{$0.kind=="person"}.map(\.personID))
        var voices:[String:String]=[:]
        if !people.isEmpty {
            for person in realm.objects(RealmManualDialoguePerson.self).filter("novelID = %@ AND id IN %@ AND isDeleted = false AND aiReviewState != %@",novelID,Array(people),"rejected") {
                if !person.speakerID.isEmpty {voices[person.id]=person.speakerID}
            }
        }
        return .init(assignments:slots,voices:voices)
    }
    static func observe(realm:Realm,novelID:String,changed:@escaping()->Void)->[NotificationToken] {
        var before=inputs(realm:realm,novelID:novelID)
        func evaluate(){
            let after=inputs(realm:realm,novelID:novelID)
            guard before != after else{return}
            before=after;changed()
        }
        // Recheck even on the first notification to cover a write between
        // capturing the baseline and Realm delivering its initial collection.
        var tokens = [
            realm.objects(RealmManualDialoguePerson.self).filter("novelID = %@",novelID).observe { event in
                if case .error = event{return};evaluate()
            },
        ]
        if FixedChapterDialogueAssignments.available(realm) {
            tokens.append(realm.objects(RealmManualDialogueChapterAssignments.self).filter("novelID == %@",novelID).observe {
                if case .error = $0{return};evaluate()
            })
        }
        return tokens
    }
}

/// Writes only at first editor entry or explicit user confirmation. Playback never
/// infers a language. RealmNovel supplies the existing backup and cloud identity.
enum DialogueRuleStore {
    static func observe(realm: Realm, novelID: String, changed: @escaping () -> Void) -> NotificationToken {
        let novels = realm.objects(RealmNovel.self).filter("novelID = %@", novelID)
        var previous = novels.first?.dialogueDetectionRuleRaw
        return novels.observe { change in
            if case .update = change {
                let current = novels.first?.dialogueDetectionRuleRaw
                guard current != previous else { return }
                previous = current; changed()
            }
        }
    }
    static func configured(realm: Realm, novelID: String) -> DialogueDetectionRule? {
        RealmNovel.SearchNovelWith(realm: realm, novelID: novelID).flatMap { DialogueDetectionRule(rawValue: $0.dialogueDetectionRuleRaw) }
    }
    static func effective(realm: Realm, novelID: String) -> DialogueDetectionRule {
        configured(realm: realm, novelID: novelID) ?? .japanese
    }
    static func persistedStory(realm:Realm,novelID:String,chapter:Int)->Story? {
        guard let bulk=RealmStoryBulk.SearchStoryBulkWith(realm:realm,novelID:novelID,chapterNumber:chapter),
              let data=bulk.LoadCreamAssetBinary(),
              let stories=RealmStoryBulk.StoryZipedAssetToStoryArray(zipedData:data) else {return nil}
        return stories.first {$0.novelID==novelID && $0.chapterNumber==chapter}
    }
    static func sample(realm: Realm, novelID: String) -> String {
        var text = ""
        // A bounded novel sample, not the current chapter or the device language.
        for chapter in 1...3 {
            if let story = persistedStory(realm:realm,novelID:novelID,chapter:chapter) {
                text += String(story.content.prefix(6000 - text.count)) + "\n"
            }
            if text.count >= 6000 { break }
        }
        return String(text.prefix(6000))
    }
    @discardableResult static func resolveInitial(realm: Realm, novelID: String, sample: String,
        recognize: (String) -> [DialogueRuleInference.LanguageScore] = DialogueRuleInference.recognize) throws -> DialogueDetectionRule? {
        if let saved = configured(realm: realm, novelID: novelID) { return saved }
        guard let novel = RealmNovel.SearchNovelWith(realm: realm, novelID: novelID), !novel.isDeleted else { throw CharacterAliasError.stale }
        // Once uncertainty was saved, never re-infer on another chapter or device.
        let hasLegacyAssignments = !FixedChapterDialogueAssignments.rows(realm,novelID:novelID).isEmpty
        let inferred = novel.dialogueDetectionRuleRaw.isEmpty && !hasLegacyAssignments ? DialogueRuleInference.initialRule(sample: sample, recognize: recognize) : nil
        func persist() throws {
            guard !novel.isDeleted else { throw CharacterAliasError.stale }
            if DialogueDetectionRule(rawValue: novel.dialogueDetectionRuleRaw) != nil { return }
            guard novel.dialogueDetectionRuleRaw.isEmpty || novel.dialogueDetectionRuleRaw == DialogueRuleInference.pending else { return }
            if !FixedChapterDialogueAssignments.rows(realm,novelID:novelID).isEmpty {
                novel.dialogueDetectionRuleRaw = DialogueDetectionRule.japanese.rawValue
            } else if novel.dialogueDetectionRuleRaw.isEmpty {
                novel.dialogueDetectionRuleRaw = inferred?.rawValue ?? DialogueRuleInference.pending
            }
        }
        if realm.isInWriteTransaction { try persist() } else { try realm.write { try persist() } }
        return configured(realm: realm, novelID: novelID)
    }
    static func set(realm: Realm, novelID: String, rule: DialogueDetectionRule) throws {
        guard let novel = RealmNovel.SearchNovelWith(realm: realm, novelID: novelID), !novel.isDeleted else { throw CharacterAliasError.stale }
        let update = {
            if effective(realm:realm,novelID:novelID) != rule {
                ManualDialoguePeopleCompletion.remove(realm,novelID:novelID)
            }
            novel.dialogueDetectionRuleRaw=rule.rawValue
        }
        if realm.isInWriteTransaction { update() }
        else { try realm.write(update) }
    }
}
