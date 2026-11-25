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

    static func load(realm: Realm, novelID: String, cache: StoryTextClassifier.SpeakerSettingCache, page:Int?=nil, includeAssignment: ((RealmManualDialogueAssignment) -> Bool)? = nil) -> Self {
        let rule = DialogueRuleStore.effective(realm: realm, novelID: novelID)
        let scoped = FixedChapterDialogueAssignments.rows(realm,novelID:novelID,chapter:page)
        if let includeAssignment {
            return loadRecords(scoped.filter(includeAssignment), realm: realm, novelID: novelID, cache: cache, rule: rule)
        }
        #if DEBUG && (targetEnvironment(simulator) || IRODORI_LOCAL_AUTHORED_PREVIEW)
        if IsolatedCurrentStateFixture.permits(realm) {
            return loadRecords(scoped.filter { ManualDialogueStore.includesAssignment($0, realm: realm) },
                               realm: realm, novelID: novelID, cache: cache, rule: rule)
        }
        #endif
        return loadRecords(scoped.filter{!$0.aiReviewOrigin.hasPrefix("current-state:")},
                           realm: realm, novelID: novelID, cache: cache, rule: rule)
    }

    private static func loadRecords<Rows: Collection>(_ records: Rows, realm: Realm, novelID: String,
        cache: StoryTextClassifier.SpeakerSettingCache, rule: DialogueDetectionRule) -> Self where Rows.Element == RealmManualDialogueAssignment {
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
            let names = Set(try decode(other.aliasesJSON, canonical: other.name)).union([other.name])
            if let conflict = aliases.first(where: { names.contains($0) }) { throw CharacterAliasError.ambiguous(conflict) }
        }
    }
    static func update(realm: Realm, id: String, expectedName: String, expectedAliases: String, name rawName: String, aliases: [String]) throws {
        guard realm.isInWriteTransaction, let person = realm.object(ofType: RealmManualDialoguePerson.self, forPrimaryKey: id), !person.isDeleted,
              person.name == expectedName, person.aliasesJSON == expectedAliases else { throw CharacterAliasError.stale }
        let name = try self.name(rawName), values = try normalized(aliases, canonical: name)
        // Existing ambiguous spellings can be retained; newly introduced aliases must be reviewed.
        let old = Set(try decode(person.aliasesJSON, canonical: person.name))
        try checkAmbiguity((name == person.name ? [] : [name]) + values.filter { !old.contains($0) }, personID: id, novelID: person.novelID, realm: realm)
        person.name = name; person.aliasesJSON = try encode(values, canonical: name); person.updatedDate = Date()
        if person.aiReviewState == "pending" {person.aiReviewState = ""}
    }
}

/// Source of truth for the fixed-key chapter value. Do not mirror the
/// legacy UUID records: a remote winner represents the complete chapter.
enum FixedChapterDialogueAssignments {
    enum Failure:Error {case invalidValue,staleBody,wrongTransaction}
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
            case "normal":return personID.isEmpty && speakerID.isEmpty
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
        return value.entries
    }
    static func put(_ realm:Realm,novelID:String,chapter:Int,_ value:Value)throws {
        guard realm.isInWriteTransaction else{throw Failure.wrongTransaction}
        guard chapter>0,!novelID.isEmpty,value.valid else{throw Failure.invalidValue}
        let e=JSONEncoder();e.outputFormatting=[.sortedKeys]
        let payload=try e.encode(value)
        guard payload.count<=maxPayload else{throw Failure.invalidValue}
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
        var entries=try writableEntries(realm,novelID:novelID,chapter:chapter,hash:expectedBodyHash).filter{!selected.contains($0.range)}
        if let kind {entries += selected.map{Entry(location:$0.location,length:$0.length,kind:kind,personID:personID,speakerID:speakerID,
            writeID:entryIDs[$0] ?? UUID().uuidString,updated:Date())}}
        try put(realm,novelID:novelID,chapter:chapter,Value(bodyHash:expectedBodyHash,entries:entries))
    }
    static func available(_ realm:Realm)->Bool {
        realm.schema.objectSchema.contains{$0.className==RealmManualDialogueChapterAssignments.className()}
    }
    static func legacyProjection(_ realm:Realm,novelID:String,chapter:Int)->Bool {
        #if DEBUG && (targetEnvironment(simulator) || IRODORI_LOCAL_AUTHORED_PREVIEW)
        if AIAnalysisRealmStore.IsolatedAuthoredEnrollment.hasMarker(realm,novel:novelID,chapter:chapter){return true}
        #endif
        return !available(realm)
    }
    static func entry(_ row:RealmManualDialogueAssignment)->Entry {
        .init(location:row.location,length:row.length,kind:row.kind,personID:row.personID,speakerID:row.speakerID,
              writeID:row.id,updated:row.updatedDate,reviewState:row.aiReviewState.isEmpty ? nil:row.aiReviewState,
              reviewOrigin:row.aiReviewOrigin.isEmpty ? nil:row.aiReviewOrigin)
    }
    private static func projection(_ entry:Entry,id:String,novelID:String,chapter:Int,hash:String)->RealmManualDialogueAssignment {
        let row=RealmManualDialogueAssignment()
        row.id=entry.writeID ?? id+":"+String(entry.location)+":"+String(entry.length)
        row.novelID=novelID;row.chapterNumber=chapter;row.contentHash=hash
        row.location=entry.location;row.length=entry.length;row.kind=entry.kind;row.personID=entry.personID
        row.speakerID=entry.speakerID;row.updatedDate=entry.updated ?? Date(timeIntervalSince1970:0)
        row.aiReviewState=entry.reviewState ?? "";row.aiReviewOrigin=entry.reviewOrigin ?? ""
        return row
    }
    static func rows(_ realm:Realm,novelID:String,chapter:Int?=nil,includeRejected:Bool=false)->[RealmManualDialogueAssignment] {
        let old=realm.objects(RealmManualDialogueAssignment.self).filter("novelID == %@ AND isDeleted == false",novelID)
        let oldScope=chapter.map{old.filter("chapterNumber == %@",$0)} ?? old
        guard available(realm) else{return Array(oldScope).filter{includeRejected || $0.aiReviewState != "rejected"}}
        let fixed=realm.objects(RealmManualDialogueChapterAssignments.self).filter("novelID == %@",novelID)
        let fixedScope=chapter.map{fixed.filter("chapterNumber == %@",$0)} ?? fixed
        var occupied=Set<Int>(), result=[RealmManualDialogueAssignment]()
        for stored in fixedScope where !legacyProjection(realm,novelID:novelID,chapter:stored.chapterNumber) {
            occupied.insert(stored.chapterNumber)
            guard let value=try? read(realm,novelID:novelID,chapter:stored.chapterNumber) else{continue}
            result += value.entries.filter{includeRejected || $0.reviewState != "rejected"}.map{
                projection($0,id:stored.id,novelID:novelID,chapter:stored.chapterNumber,hash:value.bodyHash)
            }
        }
        // Existing unpublished rows are compatibility input only until there
        // is a fixed value for the page. Even empty, deleted or stale fixed
        // values mask old rows; receiving does not rewrite either table.
        result += oldScope.filter{!occupied.contains($0.chapterNumber) && (includeRejected || $0.aiReviewState != "rejected")}
        return result
    }
    static func writableEntries(_ realm:Realm,novelID:String,chapter:Int,hash:String)throws->[Entry] {
        if row(realm,novelID:novelID,chapter:chapter) != nil {return try effective(realm,novelID:novelID,chapter:chapter,bodyHash:hash)}
        var seen=Set<NSRange>()
        return rows(realm,novelID:novelID,chapter:chapter,includeRejected:true)
            .filter{$0.contentHash==hash && !$0.aiReviewOrigin.hasPrefix("current-state:")}
            .sorted{$0.updatedDate == $1.updatedDate ? $0.id<$1.id : $0.updatedDate>$1.updatedDate}
            .map(entry).filter{$0.valid && seen.insert($0.range).inserted}
    }
    static func append(_ realm:Realm,_ entries:[RealmManualDialogueAssignment])throws {
        for group in Dictionary(grouping:entries,by:{key(novelID:$0.novelID,chapter:$0.chapterNumber)}).values {
            guard let first=group.first else{continue}
            let n=first.novelID,c=first.chapterNumber,h=first.contentHash
            if legacyProjection(realm,novelID:n,chapter:c) {
                group.forEach{realm.add($0,update:.modified)};continue
            }
            guard let body=DialogueRuleStore.persistedStory(realm:realm,novelID:n,chapter:c),
                  ManualDialogueDetector.hash(body.content)==h,group.allSatisfy({$0.contentHash==h}) else{throw Failure.staleBody}
            let new=group.map(entry),ranges=Set(new.map(\.range))
            let existing=try writableEntries(realm,novelID:n,chapter:c,hash:h)
            guard !existing.contains(where:{ranges.contains($0.range) && $0.reviewState != "rejected"}) else{throw Failure.invalidValue}
            try put(realm,novelID:n,chapter:c,.init(bodyHash:h,entries:existing.filter{!ranges.contains($0.range)}+new))
        }
    }
    static func replace(_ realm:Realm,row expected:RealmManualDialogueAssignment,with replacement:Entry?)throws {
        let n=expected.novelID,c=expected.chapterNumber,h=expected.contentHash
        guard available(realm),!legacyProjection(realm,novelID:n,chapter:c) else{throw Failure.staleBody}
        let entries:[Entry]
        if let value=try read(realm,novelID:n,chapter:c) {
            guard value.bodyHash==h else{throw Failure.staleBody}
            entries=value.entries
        } else {
            // A local explicit edit can promote the visible old chapter. It
            // must not switch a known different body back to a stale hash.
            if let current=DialogueRuleStore.persistedStory(realm:realm,novelID:n,chapter:c),
               ManualDialogueDetector.hash(current.content) != h {throw Failure.staleBody}
            entries=try writableEntries(realm,novelID:n,chapter:c,hash:h)
        }
        guard let selected=entries.first(where:{$0.range==NSRange(location:expected.location,length:expected.length)}),
              projection(selected,id:key(novelID:n,chapter:c),novelID:n,chapter:c,hash:h).id==expected.id,
              selected==entry(expected) || selected.writeID==nil && selected.range==entry(expected).range
        else{throw Failure.invalidValue}
        try put(realm,novelID:n,chapter:c,.init(bodyHash:h,entries:entries.filter{$0.range != selected.range}+(replacement.map{[$0]} ?? [])))
    }
    static func find(_ realm:Realm,novelID:String,chapter:Int,id:String)->RealmManualDialogueAssignment? {
        rows(realm,novelID:novelID,chapter:chapter,includeRejected:true).first{$0.id==id}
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
            if available(realm) {try localBodyChanged(realm,novelID:story.novelID,chapter:story.chapterNumber,oldHash:oldHash,newHash:newHash)}
            guard DialogueRuleStore.persistedStory(realm:realm,novelID:story.novelID,chapter:story.chapterNumber)?.content==story.content
            else{throw Failure.staleBody}
            ManualDialogueStore.pruneDetachedReceipts(realm,novelID:story.novelID,chapter:story.chapterNumber,oldHash:oldHash)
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

enum ManualDialogueStore {
    static func effectivePersonID(realm:Realm,novel:String,id:String)->String? {
        #if DEBUG && targetEnvironment(simulator)
        return try? IsolatedCurrentPersonMerge.effectiveID(realm,novel:novel,id:id)
        #else
        return id
        #endif
    }

    static func includesAssignment(_ row: RealmManualDialogueAssignment, realm: Realm) -> Bool {
        let managed = row.aiReviewOrigin.hasPrefix("current-state:")
        #if DEBUG && (targetEnvironment(simulator) || IRODORI_LOCAL_AUTHORED_PREVIEW)
        if AIAnalysisRealmStore.IsolatedAuthoredEnrollment.hasMarker(realm, novel: row.novelID, chapter: row.chapterNumber) {
            guard managed,
                  AIAnalysisRealmStore.IsolatedAuthoredEnrollment.visibilityIsAuthorized(realm, novel: row.novelID, chapter: row.chapterNumber),
                  let store = try? AIReviewCloudBoundary.CurrentAssignment.Store(
                realm: realm, source: realm, projectsEffectiveRows: true) else { return false }
            return store.includesEffectiveRow(row)
        }
        #endif
        // Never interpret a managed row in an unmanaged/legacy reader.
        return !managed
    }

    static func setDialogueRanges(realm: Realm, novelID: String, chapter: Int, hash: String, ranges: [NSRange],
                                  kind: String, personID: String, speakerID: String,
                                  isolatedProjection: Bool = false, pending: Bool = false, projectionOwner: String = "") throws {
        guard realm.isInWriteTransaction else { throw AIAnalysisError.stale }
        if isolatedProjection || pending || !projectionOwner.isEmpty {
            #if DEBUG && (targetEnvironment(simulator) || IRODORI_LOCAL_AUTHORED_PREVIEW)
            guard isolatedProjection, IsolatedCurrentStateFixture.permits(realm) else { throw AIAnalysisError.stale }
            #else
            throw AIAnalysisError.stale
            #endif
        }
        #if DEBUG && (targetEnvironment(simulator) || IRODORI_LOCAL_AUTHORED_PREVIEW)
        if !isolatedProjection, try AIAnalysisRealmStore.IsolatedAuthoredEnrollment.editIfEnrolled(realm,
            novel: novelID, chapter: chapter, hash: hash, ranges: ranges, edit: {
                switch kind {
                case "person" where speakerID.isEmpty: return .set(.person(personID))
                case "speaker" where personID.isEmpty: return .set(.voice(speakerID))
                case "normal" where personID.isEmpty && speakerID.isEmpty: return .set(.narration)
                default: throw AIAnalysisError.stale
                }
            }) { return }
        #endif
        if !isolatedProjection,!FixedChapterDialogueAssignments.legacyProjection(realm,novelID:novelID,chapter:chapter) {
            try FixedChapterDialogueAssignments.edit(realm,novelID:novelID,chapter:chapter,expectedBodyHash:hash,
                ranges:ranges,kind:kind,personID:personID,speakerID:speakerID)
            if !RealmUtil.IsUseCloudRealm(){for range in ranges {AIAnalysisRealmStore.protectAutoRange(realm:realm,novelID:novelID,chapter:chapter,hash:hash,range:range)}}
            return
        }
        let rows = Array(realm.objects(RealmManualDialogueAssignment.self).filter(
            "isDeleted = false AND novelID = %@ AND chapterNumber = %@ AND contentHash = %@", novelID, chapter, hash))
        let byRange = Dictionary(grouping: rows, by: { NSRange(location: $0.location, length: $0.length) })
        for range in ranges {
            if !isolatedProjection && !RealmUtil.IsUseCloudRealm() {
                AIAnalysisRealmStore.protectAutoRange(realm: realm, novelID: novelID, chapter: chapter, hash: hash, range: range)
            }
            let existing = byRange[range] ?? [], id = existing.first?.id
            for row in existing {
                if isolatedProjection { RealmUtil.LocalOnlyDelete(realm: realm, model: row) }
                else { RealmUtil.Delete(realm: realm, model: row) }
            }
            let row = RealmManualDialogueAssignment()
            row.id = id ?? UUID().uuidString; row.novelID = novelID; row.chapterNumber = chapter; row.contentHash = hash
            row.location = range.location; row.length = range.length; row.kind = kind
            row.personID = personID; row.speakerID = speakerID; row.updatedDate = Date()
            row.aiReviewOrigin = projectionOwner
            if pending { row.aiReviewState = AIAnalysisRealmStore.pendingState }
            realm.add(row, update: .modified)
        }
    }

    /// Ordinary dialogue clear. Its caller owns the Realm transaction and
    /// has resolved selection ranges against the editor's current document.
    static func clearDialogueRanges(realm:Realm,novelID:String,chapter:Int,hash:String,ranges:[NSRange],
                                    stageIsolatedIntent:((NSRange)throws->Void)?=nil, isolatedProjection: Bool = false)throws {
        guard realm.isInWriteTransaction else{throw AIAnalysisError.stale}
        if stageIsolatedIntent != nil || isolatedProjection {
            #if DEBUG
            #if targetEnvironment(simulator) || IRODORI_LOCAL_AUTHORED_PREVIEW
            if isolatedProjection && stageIsolatedIntent == nil {
                guard IsolatedCurrentStateFixture.permits(realm) else { throw AIAnalysisError.stale }
            } else {
                guard realm.configuration.inMemoryIdentifier != nil else { throw AIAnalysisError.stale }
            }
            #else
            guard realm.configuration.inMemoryIdentifier != nil else { throw AIAnalysisError.stale }
            #endif
            #else
            throw AIAnalysisError.stale
            #endif
        }
        #if DEBUG && (targetEnvironment(simulator) || IRODORI_LOCAL_AUTHORED_PREVIEW)
        var requiresAuthoredPath = AIAnalysisRealmStore.IsolatedAuthoredEnrollment.hasMarker(realm, novel: novelID, chapter: chapter)
        #if IRODORI_LOCAL_AUTHORED_PREVIEW && os(iOS)
        requiresAuthoredPath = requiresAuthoredPath || DeveloperAuthoredProfile.hasManagedBook(realm, novel: novelID)
        #endif
        if !isolatedProjection, requiresAuthoredPath {
            guard stageIsolatedIntent == nil,
                  try AIAnalysisRealmStore.IsolatedAuthoredEnrollment.editIfEnrolled(realm,
                    novel: novelID, chapter: chapter, hash: hash, ranges: ranges, edit: { .clear })
            else { throw AIAnalysisError.stale }
            return
        }
        #endif
        if stageIsolatedIntent==nil,!isolatedProjection,!FixedChapterDialogueAssignments.legacyProjection(realm,novelID:novelID,chapter:chapter) {
            try FixedChapterDialogueAssignments.edit(realm,novelID:novelID,chapter:chapter,expectedBodyHash:hash,ranges:ranges,kind:nil)
            if !RealmUtil.IsUseCloudRealm(){for range in ranges {AIAnalysisRealmStore.protectAutoRange(realm:realm,novelID:novelID,chapter:chapter,hash:hash,range:range)}}
            return
        }
        let rows=Array(realm.objects(RealmManualDialogueAssignment.self).filter(
            "isDeleted = false AND novelID = %@ AND chapterNumber = %@ AND contentHash = %@",novelID,chapter,hash))
        let byRange=Dictionary(grouping:rows,by:{NSRange(location:$0.location,length:$0.length)})
        for range in ranges {
            if !isolatedProjection && !RealmUtil.IsUseCloudRealm(){AIAnalysisRealmStore.protectAutoRange(realm:realm,novelID:novelID,chapter:chapter,hash:hash,range:range)}
            for row in byRange[range] ?? [] {
                if isolatedProjection { RealmUtil.LocalOnlyDelete(realm: realm, model: row) }
                else { RealmUtil.Delete(realm:realm,model:row) }
            }
            try stageIsolatedIntent?(range)
        }
    }


    static func pruneDetachedReceipts(_ realm:Realm,novelID:String,chapter:Int?=nil,oldHash:String?=nil,oldRule:String?=nil) {
        guard realm.schema.objectSchema.contains(where:{$0.className==RealmManualDialogueAIPhaseReceipt.className()}) else{return}
        let receipts=realm.objects(RealmManualDialogueAIPhaseReceipt.self).filter("novelID == %@",novelID)
        let removedBook=chapter==nil && oldHash==nil && oldRule==nil
        let rows=Array(receipts).filter{row in
            guard !removedBook else{return true}
            // The direct-run cursor still distinguishes commit from a saved
            // response after local body/rule edits. Book deletion removes it.
            guard row.disposition != AIAnalysisRealmStore.directProgress else{return false}
            guard chapter.map({row.chapter==$0}) ?? true,
                  oldHash.map({row.contentHash==$0}) ?? true,oldRule.map({row.ruleIdentity==$0}) ?? true else{return false}
            // Pending review or an admitted origin still attached to any
            // surviving ordinary assignment/person isn't disposable.
            guard row.disposition != AIAnalysisRealmStore.pendingState else{return false}
            let id=row.id,birth=id+":"+row.runID
            guard realm.objects(RealmManualDialoguePerson.self).filter(
                "novelID==%@ AND isDeleted==false AND aiReviewState==%@ AND (aiReviewOrigin==%@ OR aiReviewOrigin==%@)",
                novelID,AIAnalysisRealmStore.pendingState,id,birth).isEmpty else{return false}
            return !FixedChapterDialogueAssignments.rows(realm,novelID:novelID,chapter:row.chapter)
                .contains(where:{$0.aiReviewState==AIAnalysisRealmStore.pendingState && ($0.aiReviewOrigin==id || $0.aiReviewOrigin==birth)})
        }
        #if DEBUG && (targetEnvironment(simulator) || IRODORI_LOCAL_AUTHORED_PREVIEW)
        if realm.schema.objectSchema.contains(where:{$0.className==AIReviewBodyAuthorityRecord.className()}) {
            for row in rows {
                if let owner=realm.object(ofType:AIReviewBodyAuthorityRecord.self,forPrimaryKey:"receipt-owner-v1:"+row.id){realm.delete(owner)}
            }
        }
        #endif
        realm.delete(rows)
    }
    /// Called around the local author's explicit chapter deletion only.
    /// Capture persisted hashes for sparse existing assignment/receipt pages.
    static func trackedHashesBeforeLocalDeletion(_ realm:Realm,novelID:String,from first:Int)->[Int:String] {
        var pages=Set<Int>()
        if FixedChapterDialogueAssignments.available(realm) {
            pages.formUnion(realm.objects(RealmManualDialogueChapterAssignments.self)
                .filter("novelID==%@ AND chapterNumber >= %@",novelID,first).map(\.chapterNumber))
        }
        pages.formUnion(realm.objects(RealmManualDialogueAIPhaseReceipt.self)
            .filter("novelID==%@ AND chapter >= %@",novelID,first).map(\.chapter))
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
            pruneDetachedReceipts(realm,novelID:novelID,chapter:page,oldHash:oldHash)
        }
    }
    static func removeNovel(realm: Realm, novelID: String) {
        pruneDetachedReceipts(realm,novelID:novelID)
        if FixedChapterDialogueAssignments.available(realm) {
            for row in Array(realm.objects(RealmManualDialogueChapterAssignments.self).filter("novelID == %@",novelID)) {
                RealmUtil.Delete(realm:realm,model:row)
            }
        }
        for p in realm.objects(RealmManualDialoguePerson.self).filter("novelID = %@ AND isDeleted = false", novelID) { RealmUtil.Delete(realm: realm, model: p) }
        for a in realm.objects(RealmManualDialogueAssignment.self).filter("novelID = %@ AND isDeleted = false", novelID) { RealmUtil.Delete(realm: realm, model: a) }
    }

    /// Called in the same write transaction as a future speaker rename. Missing/deleted references
    /// are deliberately retained and shown as needing review; they never target another speaker.
    static func renameSpeakerReferences(realm: Realm, from: String, to: String) {
        for p in realm.objects(RealmManualDialoguePerson.self).filter("speakerID = %@", from) { p.speakerID = to; p.updatedDate = Date() }
        for a in realm.objects(RealmManualDialogueAssignment.self).filter("speakerID = %@", from) { a.speakerID = to; a.updatedDate = Date() }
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

    static let personKeys = ["id", "novelID", "name", "aliasesJSON", "avatarStyleJSON", "speakerID", "isDeleted"]
    static let assignmentKeys = ["id", "novelID", "chapterNumber", "contentHash", "location", "length", "kind", "personID", "speakerID", "isDeleted"]

    enum BackupGuardFailure: LocalizedError {
        case managed
        var errorDescription: String? {
            NSLocalizedString("ManualDialogue_ManagedBackupUnsupported",
                value: "This operation cannot preserve the dialogue review state for a managed book. Nothing was copied or restored.",
                comment: "Blocked legacy backup, restore or copy of a managed book")
        }
    }

    static func requireLegacyTransferSafe(_ realm: Realm, novelIDs: Set<String>? = nil) throws {
        if let novelIDs, novelIDs.isEmpty { return }
        #if DEBUG && IRODORI_LOCAL_AUTHORED_PREVIEW && os(iOS)
        if DeveloperAuthoredProfile.permits(realm),
           !realm.objects(RealmNovel.self).filter("novelID BEGINSWITH %@", DeveloperAuthoredProfile.bookPrefix)
                .filter({ novelIDs?.contains($0.novelID) ?? true }).isEmpty { throw BackupGuardFailure.managed }
        #endif
        #if DEBUG && (targetEnvironment(simulator) || IRODORI_LOCAL_AUTHORED_PREVIEW)
        try AIAnalysisRealmStore.IsolatedAuthoredEnrollment.requireNoUnportableMarker(realm, novels: novelIDs)
        if realm.schema.objectSchema.contains(where: { $0.className == AIReviewCurrentAssignmentRecord.className() }) {
            for row in realm.objects(AIReviewCurrentAssignmentRecord.self) {
                guard let stored = try? AIReviewCloudBoundary.CurrentAssignment.StoredAssignment(row) else {
                    throw BackupGuardFailure.managed
                }
                if case .linked = stored, novelIDs?.contains(stored.slot.page.novelID) ?? true {
                    throw BackupGuardFailure.managed // includes a clear with no ordinary row
                }
            }
        }
        #endif
        // Fail closed even if the schema/config needed for managed
        // metadata is unavailable but an owned row survived.
        if realm.schema.objectSchema.contains(where: { $0.className == RealmManualDialogueAssignment.className() }) {
            let rows = realm.objects(RealmManualDialogueAssignment.self).filter("aiReviewOrigin BEGINSWITH %@", "current-state:")
            if novelIDs.map({ !rows.filter("novelID IN %@", Array($0)).isEmpty }) ?? !rows.isEmpty {
                throw BackupGuardFailure.managed
            }
        }
    }

    static func requireLegacyDialogueRestoreSafe(_ realm: Realm, data: [String: Any]) throws {
        if (try? requireLegacyTransferSafe(realm)) != nil { return }
        var novels = Set<String>()
        let models = Set(realm.schema.objectSchema.map(\.className))
        for row in data["people"] as? [[String: Any]] ?? [] {
            if let novel = row["novelID"] as? String { novels.insert(novel) }
            if models.contains(RealmManualDialoguePerson.className()),
               let id = row["id"] as? String,
               let existing = realm.object(ofType: RealmManualDialoguePerson.self, forPrimaryKey: id) {
                novels.insert(existing.novelID)
            }
        }
        for row in data["assignments"] as? [[String: Any]] ?? [] {
            if let novel = row["novelID"] as? String { novels.insert(novel) }
            if models.contains(RealmManualDialogueAssignment.className()),
               let id = row["id"] as? String,
               let existing = realm.object(ofType: RealmManualDialogueAssignment.self, forPrimaryKey: id) {
                novels.insert(existing.novelID)
            }
        }
        for row in data["chapterAssignments"] as? [[String:Any]] ?? [] {
            if let novel=row["novelID"] as? String {novels.insert(novel)}
        }
        try requireLegacyTransferSafe(realm, novelIDs: novels)
    }

    static func export(realm: Realm, novelIDs: Set<String>? = nil) throws -> [String:Any] {
        try requireLegacyTransferSafe(realm, novelIDs: novelIDs)
        func rows<T: Object>(_ objects: Results<T>, keys: [String]) -> [[String:Any]] {
            objects.filter { novelIDs?.contains($0.value(forKey: "novelID") as? String ?? "") ?? true }.map { obj in
                var row = obj.dictionaryWithValues(forKeys: keys)
                if let p = obj as? RealmManualDialoguePerson { row["updatedDate"] = NiftyUtility.Date2ISO8601String(date: p.updatedDate) }
                if let a = obj as? RealmManualDialogueAssignment { row["updatedDate"] = NiftyUtility.Date2ISO8601String(date: a.updatedDate) }
                return row
            }
        }
        var chapters:[[String:Any]]=[]
        var canonicalPages=Set<String>()
        if FixedChapterDialogueAssignments.available(realm) {
            for row in realm.objects(RealmManualDialogueChapterAssignments.self) where novelIDs?.contains(row.novelID) ?? true {
                canonicalPages.insert(FixedChapterDialogueAssignments.key(novelID:row.novelID,chapter:row.chapterNumber))
                if row.isDeleted {continue}
                guard let value=try FixedChapterDialogueAssignments.read(realm,novelID:row.novelID,chapter:row.chapterNumber)
                else{throw BackupGuardFailure.managed}
                // As before, normal archives carry committed assignments only.
                let entries=value.entries.filter{($0.reviewState ?? "").isEmpty}
                let data=try JSONEncoder().encode(FixedChapterDialogueAssignments.Value(bodyHash:value.bodyHash,entries:entries))
                chapters.append(["novelID":row.novelID,"chapterNumber":row.chapterNumber,"payload":data.base64EncodedString()])
            }
        }
        let legacy=rows(realm.objects(RealmManualDialogueAssignment.self).filter("aiReviewState = ''"),keys:assignmentKeys).filter {
            guard let n=$0["novelID"] as? String,let c=$0["chapterNumber"] as? Int else{return false}
            return !canonicalPages.contains(FixedChapterDialogueAssignments.key(novelID:n,chapter:c))
        }
        return ["people": rows(realm.objects(RealmManualDialoguePerson.self).filter("aiReviewState = ''"), keys: personKeys),
                "assignments": legacy,"chapterAssignments":chapters]
    }

    static func restore(realm: Realm, data: [String:Any], speakerIDMap: [String:String] = [:]) throws {
        try requireLegacyDialogueRestoreSafe(realm, data: data)
        func date(_ row: [String:Any]) -> Date {
            (row["updatedDate"] as? String).flatMap { NiftyUtility.ISO8601String2Date(iso8601String: $0) } ?? Date(timeIntervalSince1970: 0)
        }
        typealias Fixed=FixedChapterDialogueAssignments
        var fixedPages:[(String,Int,Fixed.Value)]=[]
        if let chapters=data["chapterAssignments"] as? [[String:Any]], !chapters.isEmpty {
            guard Fixed.available(realm) else{throw BackupGuardFailure.managed}
            var seen=Set<String>()
            for row in chapters {
                guard let novel=row["novelID"] as? String,!novel.isEmpty,let chapter=row["chapterNumber"] as? Int,chapter>0,
                      let encoded=row["payload"] as? String,encoded.utf8.count<=700_000,
                      let data=Data(base64Encoded:encoded),data.count<=524_288,
                      let value=try? JSONDecoder().decode(Fixed.Value.self,from:data),value.valid,
                      !value.entries.contains(where:{$0.reviewState=="pending"}),
                      seen.insert(Fixed.key(novelID:novel,chapter:chapter)).inserted
                else{throw BackupGuardFailure.managed}
                let entries=value.entries.map{ entry -> Fixed.Entry in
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
                  let speaker = row["speakerID"] as? String else { continue }
            let updated = date(row)
            if let old = realm.object(ofType: RealmManualDialoguePerson.self, forPrimaryKey: id), old.updatedDate > updated { continue }
            let aliases: String
            if let raw = row["aliasesJSON"] {
                guard let json = raw as? String, let values = try? CharacterAliases.decode(json, canonical: name),
                      let encoded = try? CharacterAliases.encode(values, canonical: name) else { continue }
                aliases = encoded
            } else { aliases = realm.object(ofType: RealmManualDialoguePerson.self, forPrimaryKey: id)?.aliasesJSON ?? "[]" }
            let obj = RealmManualDialoguePerson(); obj.aliasesJSON = aliases; obj.id = id; obj.novelID = novelID
            let oldAvatar = realm.object(ofType: RealmManualDialoguePerson.self, forPrimaryKey: id)?.avatarStyleJSON ?? ""
            obj.avatarStyleJSON = (row["avatarStyleJSON"] as? String).flatMap { $0.utf8.count <= 1024 ? $0 : nil } ?? oldAvatar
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

    static func requireNoLocalAIReviewBeforeCopy(_ from:Realm)throws {
        try requireLegacyTransferSafe(from)
        // Realm mode conversion deletes its source database after success.
        // Never silently discard a local review, including empty results.
        let models=Set(from.schema.objectSchema.map(\.className))
        func has<T:Object>(_ type:T.Type)->Bool{models.contains(type.className())}
        // Narrow legacy/transfer Realm configurations deliberately omit
        // unrelated tables; never query a type outside that configuration.
        guard (!has(RealmManualDialogueAIPhaseReceipt.self) || from.objects(RealmManualDialogueAIPhaseReceipt.self).filter("disposition != %@",AIAnalysisRealmStore.directProgress).isEmpty),
              (!has(RealmManualDialogueAIOutboundIntent.self) || from.objects(RealmManualDialogueAIOutboundIntent.self).isEmpty),
              (!has(RealmManualDialoguePerson.self) || from.objects(RealmManualDialoguePerson.self).filter("aiReviewState != ''").isEmpty),
              (!has(RealmManualDialogueAssignment.self) || from.objects(RealmManualDialogueAssignment.self).filter("aiReviewState != ''").isEmpty),
              (!has(RealmManualDialogueChapterAssignments.self) || from.objects(RealmManualDialogueChapterAssignments.self).allSatisfy({ row in
                  if row.isDeleted {return true}
                  guard let value=try? FixedChapterDialogueAssignments.read(from,novelID:row.novelID,chapter:row.chapterNumber) else{return false}
                  return value.entries.allSatisfy{($0.reviewState ?? "").isEmpty || $0.reviewState=="rejected"}
              })) else {
            throw AIAnalysisError.stale
        }
    }

    static func copy(from: Realm, to: Realm) throws {
        try requireNoLocalAIReviewBeforeCopy(from)
        try requireLegacyTransferSafe(to)
        try to.write {
            // This is the same-device Realm mode conversion, not a backup or
            // SyncObject path. Carry the local retry proof with canonical data.
            let receiptClass = RealmManualDialogueAIPhaseReceipt.className()
            if from.schema.objectSchema.contains(where: {$0.className == receiptClass}) {
                let progress = from.objects(RealmManualDialogueAIPhaseReceipt.self)
                    .filter("disposition == %@",AIAnalysisRealmStore.directProgress)
                if !progress.isEmpty {
                    guard to.schema.objectSchema.contains(where: {$0.className == receiptClass}) else {throw BackupGuardFailure.managed}
                    for row in progress {to.add(RealmManualDialogueAIPhaseReceipt(value:row),update:.modified)}
                }
            }
            for p in from.objects(RealmManualDialoguePerson.self) { to.add(RealmManualDialoguePerson(value: p), update: .modified) }
            if FixedChapterDialogueAssignments.available(from),FixedChapterDialogueAssignments.available(to) {
                for row in from.objects(RealmManualDialogueChapterAssignments.self) {
                    to.add(RealmManualDialogueChapterAssignments(value:row),update:.modified)
                }
            } else if FixedChapterDialogueAssignments.available(from),!from.objects(RealmManualDialogueChapterAssignments.self).isEmpty {
                throw BackupGuardFailure.managed
            }
            for a in from.objects(RealmManualDialogueAssignment.self) {
                if FixedChapterDialogueAssignments.available(to),to.object(ofType:RealmManualDialogueChapterAssignments.self,
                    forPrimaryKey:FixedChapterDialogueAssignments.key(novelID:a.novelID,chapter:a.chapterNumber)) != nil {continue}
                to.add(RealmManualDialogueAssignment(value:a),update:.modified)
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
            realm.objects(RealmManualDialogueAssignment.self).filter("novelID = %@",novelID).observe { event in
                if case .error = event{return};evaluate()
            }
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
        let hasLegacyAssignments = !realm.objects(RealmManualDialogueAssignment.self).filter("novelID = %@ AND isDeleted = false", novelID).isEmpty
        let inferred = novel.dialogueDetectionRuleRaw.isEmpty && !hasLegacyAssignments ? DialogueRuleInference.initialRule(sample: sample, recognize: recognize) : nil
        func persist() throws {
            guard !novel.isDeleted else { throw CharacterAliasError.stale }
            if DialogueDetectionRule(rawValue: novel.dialogueDetectionRuleRaw) != nil { return }
            guard novel.dialogueDetectionRuleRaw.isEmpty || novel.dialogueDetectionRuleRaw == DialogueRuleInference.pending else { return }
            if !realm.objects(RealmManualDialogueAssignment.self).filter("novelID = %@ AND isDeleted = false", novelID).isEmpty {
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
            let old=DialogueDetectionRule(rawValue:novel.dialogueDetectionRuleRaw)
            novel.dialogueDetectionRuleRaw=rule.rawValue
            if let old,old != rule {ManualDialogueStore.pruneDetachedReceipts(realm,novelID:novelID,oldRule:old.rawValue)}
        }
        if realm.isInWriteTransaction { update() }
        else { try realm.write(update) }
    }
}
